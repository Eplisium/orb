import AppKit
import ImageIO
import ORBCore
import ORBDesign
import SwiftUI
import UniformTypeIdentifiers

/// Unpinned requests can be routed to any endpoint. A slug pin is shown only
/// when it names exactly one advertised endpoint; otherwise its capabilities
/// and price would not describe a uniquely selected route.
struct ImageStudioCapabilities {
    let endpoints: [ImageModelEndpoint]
    let pinnedSlug: String?

    init(endpoints: [ImageModelEndpoint], pinnedSlug: String?) {
        self.endpoints = endpoints
        if let pinnedSlug, endpoints.filter({ $0.providerSlug == pinnedSlug }).count == 1 {
            self.pinnedSlug = pinnedSlug
        } else {
            self.pinnedSlug = nil
        }
    }

    var applicable: [ImageModelEndpoint] {
        guard let pinnedSlug else { return endpoints }
        return endpoints.filter { $0.providerSlug == pinnedSlug }
    }

    func supports(_ parameter: String) -> Bool {
        !applicable.isEmpty && applicable.allSatisfy { $0.supportedParameters[parameter] != nil }
    }

    func options(_ parameter: String) -> [String] {
        guard let first = applicable.first,
            case .enumValues(let values) = first.supportedParameters[parameter]
        else { return ["auto"] }
        let common = values.filter { value in
            applicable.allSatisfy {
                if case .enumValues(let accepted) = $0.supportedParameters[parameter] { return accepted.contains(value) }
                return false
            }
        }
        return ["auto"] + common.filter { $0 != "auto" }
    }

    var maximumCount: Int {
        guard supports("n") else { return 1 }
        let limits = applicable.compactMap { endpoint -> Int? in
            if case .range(_, let maximum) = endpoint.supportedParameters["n"] { return Int(maximum) }
            return nil
        }
        return max(1, min(10, limits.min() ?? 1))
    }

    var referenceLimit: Int? {
        guard !applicable.isEmpty else { return nil }
        let limits = applicable.map { endpoint -> Int in
            if case .range(_, let maximum) = endpoint.supportedParameters["input_references"] {
                return max(0, min(16, Int(maximum)))
            }
            return 0 // The endpoint's definitive parameter set does not list references.
        }
        return limits.min()
    }

    func referenceError(count: Int) -> String? {
        let limit = referenceLimit ?? 16
        return count > limit ? "Selected \(count) references; this route allows at most \(limit). Remove images or change provider before generating." : nil
    }
}

enum MediaStudioImageFile {
    enum Failure: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            if case .invalid(let message) = self { return message }
            return nil
        }
    }

    static func dataURL(for url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 && size <= 20_000_000 else {
            throw Failure.invalid("Image \(url.lastPathComponent) must be nonempty and at most 20 MB.")
        }
        let data = try Data(contentsOf: url)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let type = CGImageSourceGetType(source) as String?,
            let mime = UTType(type)?.preferredMIMEType,
            ["image/png", "image/jpeg", "image/gif", "image/heic", "image/webp"].contains(mime)
        else {
            throw Failure.invalid("\(url.lastPathComponent) is not a supported image (PNG, JPEG, GIF, HEIC, or WebP).")
        }
        return "data:\(mime);base64,\(data.base64EncodedString())"
    }

    /// Reads and base64-encodes files on a background task (STUDIO-10), so a
    /// batch of large references never blocks the main actor. Same output,
    /// in the same order, as calling `dataURL(for:)` for each URL.
    static func dataURLsOffMain(_ urls: [URL]) async throws -> [String] {
        guard !urls.isEmpty else { return [] }
        return try await Task.detached(priority: .userInitiated) {
            try urls.map { try dataURL(for: $0) }
        }.value
    }
}

// MARK: - Images studio
//
// Dedicated `POST /images` playground: model picker, prompt, size/quality
// knobs, reference images, gallery with save, and cost tracking.

struct ImagesView: View {
    private var service = StudioServices.shared.images
    private var saved = SavedCreationsStore.shared
    @StudioState("ImagesView.prompt") private var prompt = ""
    @StudioState("ImagesView.selectedModelId") private var selectedModelId = ""
    @StudioState("ImagesView.imageCount") private var imageCount = 1
    @StudioState("ImagesView.aspectRatio") private var aspectRatio = "auto"
    @StudioState("ImagesView.resolution") private var resolution = "auto"
    @StudioState("ImagesView.quality") private var quality = "auto"
    @StudioState("ImagesView.seedText") private var seedText = ""
    @StudioState("ImagesView.referenceURLs") private var referenceURLs: [URL] = []
    @StudioState("ImagesView.selectedProviderSlug") private var selectedProviderSlug = ""
    @StudioState("ImagesView.errorMessage") private var errorMessage: String? = nil
    @StudioState("ImagesView.results") private var results: [GeneratedImage] = []
    @StudioState("ImagesView.endpoints") private var endpoints: [ImageModelEndpoint] = []
    @StudioState("ImagesView.endpointError") private var endpointError: String? = nil
    @StudioState("ImagesView.totalCost") private var totalCost = 0.0
    @AppStorage(PlaygroundModelDefaults.agentKey) private var pinnedAgentModelId = ""
    @AppStorage(PlaygroundModelDefaults.chatKey) private var chatDefaultModelId = ""
    @StudioState("ImagesView.isEnhancing") private var isEnhancing = false
    @StudioState("ImagesView.promptBeforeEnhance") private var promptBeforeEnhance: String? = nil
    @StudioState("ImagesView.pendingImages") private var pendingImages = 0
    @StudioState("ImagesView.configuredModelId") private var configuredModelId = ""
    /// The in-flight generation run, so Cancel can stop it.
    @StudioState("ImagesView.runTasks") private var runTasks: [UUID: Task<Void, Never>] = [:]
    /// Partial-failure / cancellation summary of the last run.
    @StudioState("ImagesView.runSummary") private var runSummary: String? = nil
    /// Preset staged by Apply; consumed (when it matches) by the model/provider reset handlers.
    @State private var pendingPreset: ImagePresetValues? = nil
    /// The endpoint lookup for the selected model; Generate waits for it.
    @State private var endpointLookup = ImageEndpointLookup()
    @Environment(ShellController.self) private var shell
    @StudioState("ImagesView.promptHistoryRevision") private var promptHistoryRevision = 0
    // periphery:ignore - storage for a $binding; Periphery misses projected-value reads
    @State private var referenceDropTargeted = false
    private let promptHistory = StudioPromptHistory(studio: .images)

    private let accent = ORBTheme.accent
    /// Images per press, and the ceiling of unfinished images across overlapping runs.
    private static let maxImagesPerRun = 10
    private static let maxPendingImages = 20

    struct GeneratedImage: Identifiable {
        let id = UUID()
        let attachment: ChatImageAttachment
        let modelId: String
        var savedID: UUID?
        var saveError: String?
    }

    var body: some View {
        HStack(spacing: 0) {
            controlsColumn
            Rectangle().fill(.orbSurface(0.07)).frame(width: 1)
            galleryColumn
        }
        .task {
            await service.fetchModels()
            if selectedModelId.isEmpty { selectedModelId = service.models.first?.id ?? "" }
        }
        .task(id: selectedModelId) {
            // Returning to the page re-runs this task; only reset the options
            // when the model actually changed, so settings survive navigation.
            if configuredModelId == selectedModelId, !endpoints.isEmpty { return }
            configuredModelId = selectedModelId
            endpoints = []
            endpointError = nil
            let o = PresetReset.imageOptions(afterChangingTo: selectedModelId, pending: pendingPreset)
            if o == .defaults { pendingPreset = nil }
            aspectRatio = o.aspect
            resolution = o.resolution
            quality = o.quality
            imageCount = o.count
            selectedProviderSlug = o.provider
            guard !selectedModelId.isEmpty else { return }
            let requested = selectedModelId
            let lookup = endpointLookup.begin()
            let outcome: Result<[ImageModelEndpoint], Error>
            do { outcome = .success(try await service.fetchImageModelEndpoints(modelID: requested)) } catch { outcome = .failure(error) }
            // A quick model switch supersedes this lookup: its endpoints are
            // stale and its cancellation is not a failure worth a banner.
            guard endpointLookup.finish(lookup), !Task.isCancelled, selectedModelId == requested else { return }
            switch outcome {
            case .success(let fetched): endpoints = fetched
            case .failure(let error):
                if !(error is CancellationError) { endpointError = error.localizedDescription }
            }
        }
        .task {
            CreationActions.pruneStaging(); Self.cleanEditReferences(keeping: referenceURLs)
        }
        .onChange(of: selectedProviderSlug) { _, _ in
            if imageCount > maximumCount { imageCount = maximumCount }
            let r = PresetReset.imageProviderChange(to: selectedProviderSlug, model: selectedModelId, pending: pendingPreset)
            if !r.keepPending { pendingPreset = nil }
            aspectRatio = r.aspect
            resolution = r.resolution
            quality = r.quality
        }
    }

    // MARK: Controls

    private var controlsColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                StudioHeader(title: "Images", subtitle: "Text-to-image generation", icon: "photo.fill", accent: accent) {
                    StudioPresetMenu(
                        studio: .images,
                        snapshot: {
                            StudioPreset.imageSettings(
                                model: selectedModelId, count: imageCount, aspect: aspectRatio,
                                resolution: resolution, quality: quality, provider: selectedProviderSlug)
                        },
                        apply: { preset in
                            let v = ImagePresetValues(preset, maxCount: Self.maxImagesPerRun)
                            pendingPreset = v
                            if !v.model.isEmpty { selectedModelId = v.model }
                            imageCount = v.count; aspectRatio = v.aspect
                            resolution = v.resolution; quality = v.quality
                            selectedProviderSlug = v.provider
                        })
                }

                modelPicker
                if !endpoints.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        StudioLabel("Provider Routing")
                        Picker("Provider", selection: $selectedProviderSlug) {
                            Text("Automatic routing").tag("")
                            ForEach(pinOptions, id: \.providerSlug) { endpoint in
                                Text(endpoint.providerName).tag(endpoint.providerSlug)
                            }
                        }.labelsHidden()
                        Text(
                            selectedEndpoint == nil
                                ? "Auto routing: settings require support from every listed endpoint. Prices are estimates, not a selected route."
                                : "Pinned to \(selectedEndpoint!.providerName); fallback to other providers disabled."
                        )
                        .font(.caption2).foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        StudioLabel("Prompt")
                        Spacer(minLength: 0)
                        StudioPromptHistoryMenu(
                            history: promptHistory, onPick: { prompt = $0 },
                            revision: promptHistoryRevision)
                    }
                    StudioPromptEditor(
                        text: $prompt, placeholder: "Describe the image you want…",
                        accessibilityLabel: "Image prompt")
                    enhanceRow
                }

                StudioCard(title: "Options") {
                    StudioGrid {
                        StudioField("Count") {
                            Stepper("\(imageCount)", value: $imageCount, in: 1...Self.maxImagesPerRun)
                        }
                        StudioField("Aspect") {
                            Picker("Aspect", selection: $aspectRatio) {
                                ForEach(options("aspect_ratio"), id: \.self) { Text($0).tag($0) }
                            }.labelsHidden()
                        }
                        StudioField("Quality") {
                            Picker("Quality", selection: $quality) {
                                ForEach(options("quality"), id: \.self) { Text($0).tag($0) }
                            }.labelsHidden()
                        }
                        StudioField("Resolution") {
                            Picker("Resolution", selection: $resolution) {
                                ForEach(options("resolution"), id: \.self) { Text($0).tag($0) }
                            }.labelsHidden()
                        }
                    }
                    StudioField("Seed (optional)") {
                        TextField("random", text: $seedText)
                            .textFieldStyle(.roundedBorder)
                            .disabled(!supports("seed"))
                    }
                }

                referenceRow
                if !referenceURLs.isEmpty && selectedImageModel?.architecture?.takesReferenceImages != true {
                    Text("This model does not accept reference images. Remove them before generating.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let warning = capabilities.referenceError(count: referenceURLs.count) {
                    Text(warning).font(.caption).foregroundStyle(.orange)
                }
                if let endpointError {
                    Text("Endpoint capabilities and prices unavailable: \(ErrorCopy.fragment(endpointError)). Only default settings are available.")
                        .font(.caption2).foregroundStyle(.orange)
                }
                if let endpoint = selectedEndpoint, !endpoint.pricing.isEmpty {
                    Text(
                        "\(endpoint.providerName) advertised rates (actual charge may vary): "
                            + endpoint.pricing.map { "\($0.billable): $\(String(format: "%.4f", $0.costUSD))/\($0.unit)\($0.variant.map { " (\($0))" } ?? "")" }
                            .joined(separator: " · ")
                    )
                    .font(.caption2).foregroundStyle(.secondary)
                } else if !endpoints.isEmpty {
                    Text("Provider rates differ; pin a provider to inspect its advertised pricing. Actual charge is reported after generation.")
                        .font(.caption2).foregroundStyle(.secondary)
                }

            }
            .padding(18)
        }
        // Pinned footer, as in Video: the primary action and the outcome of
        // the last run stay visible however tall the form grows. They used to
        // sit at the end of the scroll content, below the fold at the default
        // window size.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StudioPinnedFooter {
                if let errorMessage {
                    PlaygroundErrorBanner(message: errorMessage) { self.errorMessage = nil }
                }
                if let runSummary {
                    PlaygroundErrorBanner(message: runSummary) { self.runSummary = nil }
                }

                if endpointLookup.isInFlight {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Checking model options…").font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                StudioPrimaryButton(
                    title: "Generate", busyTitle: "Generating…", isBusy: pendingImages > 0,
                    isEnabled: canGenerate, accent: accent, action: generate
                )
                .keyboardShortcut(.return, modifiers: .command)
                Text(costLine)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if pendingImages > 0 {
                    Button(role: .cancel) {
                        cancelRun()
                    } label: {
                        Label("Cancel", systemImage: "stop.circle")
                    }
                    .keyboardShortcut(.escape, modifiers: [])
                    .help("Stop waiting for the images still generating. Requests already sent may still be billed.")
                }

                if totalCost > 0 {
                    Text("Reported spend (known charges): $\(totalCost, specifier: "%.4f")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 340)
        .background(.ultraThinMaterial.opacity(0.72))
    }

    private var modelPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            StudioLabel("Model")
            if service.isLoadingModels {
                ProgressView().controlSize(.small)
            } else if service.models.isEmpty {
                Text(service.modelsError ?? "No image models found.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Retry") { Task { await service.fetchModels(force: true) } }
                    .font(.caption)
            } else {
                Picker("Model", selection: $selectedModelId) {
                    ForEach(service.models) { model in
                        Text(model.name).tag(model.id)
                    }
                }
                .labelsHidden()
                if let model = service.models.first(where: { $0.id == selectedModelId }),
                    let desc = model.description, !desc.isEmpty
                {
                    Text(CatalogDescriptionText.plain(desc))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(3)
                        .help(CatalogDescriptionText.plain(desc))
                }
            }
        }
    }

    private var referenceRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            StudioLabel("Reference Images (optional)")
            HStack(spacing: 6) {
                Button(action: chooseReferences) {
                    Label("Add", systemImage: "plus")
                }
                .buttonStyle(StudioChipButtonStyle())
                .disabled(
                    service.models.first(where: { $0.id == selectedModelId })?.architecture?.takesReferenceImages != true || capabilities.referenceLimit == 0)
                Text(referenceURLs.isEmpty ? "Guide image-to-image runs" : "\(referenceURLs.count) selected")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !referenceURLs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(referenceURLs, id: \.self) { url in
                            HStack(spacing: 4) {
                                Text(url.lastPathComponent).lineLimit(1)
                                Button {
                                    referenceURLs.removeAll { $0 == url }
                                } label: {
                                    Image(systemName: "xmark").orbFont(size: 11, weight: .bold)
                                }.buttonStyle(.plain)
                            }
                            .font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(accent.opacity(0.10))
                            .clipShape(Capsule())
                        }
                    }
                }
            }
            if service.models.first(where: { $0.id == selectedModelId })?.architecture?.takesReferenceImages == true {
                Text("Up to \(capabilities.referenceLimit ?? 16) references, 20 MB each — or drop images here. Endpoint support may vary.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(4)
        .studioFileDrop(kind: .image, isTargeted: $referenceDropTargeted) { dropReferences($0) }
    }

    // MARK: Gallery

    /// Session results whose saved creation still exists (Library deletions are reflected).
    private var sessionResults: [GeneratedImage] {
        let live = Set(saved.creations.map(\.id))
        return results.filter { ImageGallery.isVisible(savedID: $0.savedID, liveIDs: live) }
    }

    /// Latest saved images not already shown as session cards (capped).
    private var recentSaved: (items: [SavedCreation], hiddenCount: Int) {
        ImageGallery.recentSaved(saved.creations, excluding: Set(results.compactMap(\.savedID)))
    }

    private var galleryColumn: some View {
        let session = sessionResults
        let recent = recentSaved
        return Group {
            if session.isEmpty && recent.items.isEmpty && pendingImages == 0 {
                emptyGallery
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14)], spacing: 14) {
                        if pendingImages > 0 {
                            ForEach(0..<pendingImages, id: \.self) { _ in
                                ImageGeneratingPlaceholder(accent: accent)
                            }
                        }
                        ForEach(session) { result in
                            galleryCard(result)
                        }
                    }
                    .padding(.horizontal, 20).padding(.top, 20)
                    if !recent.items.isEmpty {
                        HStack {
                            Text("RECENTLY SAVED").font(.caption.bold()).foregroundStyle(.secondary)
                            Spacer()
                            Button(
                                recent.hiddenCount > 0
                                    ? "Show all \(recent.items.count + recent.hiddenCount) in Library"
                                    : "Show all in Library"
                            ) { showLibrary() }
                            .font(.caption)
                        }
                        .padding(.horizontal, 20).padding(.top, 8)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                            ForEach(recent.items) { creation in savedCard(creation) }
                        }
                        .padding(.horizontal, 20)
                    }
                    Color.clear.frame(height: 20)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Agent pin, else the Chat default, else a fast text model: never empty,
    /// so Enhance does not depend on an Agent pin (V-5).
    private var enhanceModel: String {
        PromptEnhancer.resolveModel(pinnedAgent: pinnedAgentModelId, chatDefault: chatDefaultModelId, catalog: [])
    }

    private var enhanceModelLabel: String {
        PromptEnhancer.modelLabel(pinnedAgent: pinnedAgentModelId, chatDefault: chatDefaultModelId, resolved: enhanceModel)
    }

    private var enhanceRow: some View {
        HStack(spacing: 8) {
            Button {
                Task { await enhancePrompt() }
            } label: {
                if isEnhancing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small); Text("Enhancing…")
                    }
                } else {
                    Label("Enhance with AI", systemImage: "wand.and.stars")
                }
            }
            .disabled(isEnhancing || !canEnhance)
            .help("Rewrite the prompt with \(enhanceModelLabel)")
            if let original = promptBeforeEnhance, !isEnhancing {
                Button("Undo") {
                    prompt = original; promptBeforeEnhance = nil
                }
            }
            Spacer()
            Text(enhanceModelLabel)
                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
        }
        .font(.caption)
    }

    private var canEnhance: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func enhancePrompt() async {
        let original = prompt
        isEnhancing = true
        errorMessage = nil
        defer { isEnhancing = false }
        do {
            let improved = try await PromptEnhancer.enhance(original, modelId: enhanceModel)
            promptBeforeEnhance = original
            prompt = improved
        } catch {
            errorMessage = "Prompt enhancement failed: \(error.localizedDescription)"
        }
    }

    private var emptyGallery: some View {
        StudioEmptyState(
            icon: "photo.on.rectangle.angled", title: "Your image gallery",
            message: "Pick a model and describe your image. ORB saves generated images here for later; failed saves can be retried or exported.",
            accent: accent)
    }

    /// Lightweight card for an older saved image: lazy downsampled thumbnail
    /// from the stored file — no full decode, base64, or checksum pass.
    private func savedCard(_ creation: SavedCreation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LibraryThumbnail(creation: creation, store: saved, maxPixel: 480)
                .frame(maxWidth: .infinity).frame(height: 140)
                .background(.orbSurface(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .onTapGesture { CreationActions.perform(.open, creation, in: saved) { errorMessage = $0 } }
                .help("Open")
                .creationDrag(creation, store: saved)
            HStack(spacing: 6) {
                Text(creation.prompt ?? creation.modelID).font(.caption).lineLimit(1)
                Spacer()
                CreationActionsMenu(
                    creation: creation, store: saved, onError: { errorMessage = $0 },
                    openInStudio: { StudioNavigation.openInStudio($0, shell: shell) })
            }
        }
        .padding(8)
        .background(.orbSurface(0.035), in: RoundedRectangle(cornerRadius: 12))
        .contextMenu {
            if let text = creation.prompt, !text.isEmpty { Button("Reuse Prompt") { prompt = text } }
            Button("Edit") { editSaved(creation) }
            CreationActionItems(
                creation: creation, store: saved, onError: { errorMessage = $0 },
                openInStudio: { StudioNavigation.openInStudio($0, shell: shell) })
        }
    }

    private func showLibrary(_ creationID: UUID? = nil) {
        StudioNavigation.showInLibrary(creationID, shell: shell)
    }

    private func galleryCard(_ result: GeneratedImage) -> some View {
        let savedCreation = result.savedID.flatMap { id in saved.creations.first { $0.id == id } }
        return VStack(alignment: .leading, spacing: 8) {
            Group {
                if let savedCreation {
                    AssistantImageRow(
                        images: [result.attachment], accent: accent,
                        onReusePrompt: { prompt = $0 }, showsExport: false
                    )
                    .creationDrag(savedCreation, store: saved)
                } else {
                    AssistantImageRow(
                        images: [result.attachment], accent: accent,
                        onReusePrompt: { prompt = $0 }, showsExport: false)
                }
            }
            Text(result.modelId)
                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                .lineLimit(1)
            HStack {
                if result.savedID != nil {
                    Label("Saved in ORB", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        .accessibilityLabel("Saved in the ORB library")
                    Button("View in Library") { showLibrary(result.savedID) }
                        .buttonStyle(.link)
                        .help("Show this image in the Library")
                    if let savedCreation {
                        CreationActionsMenu(
                            creation: savedCreation, store: saved, onError: { errorMessage = $0 },
                            openInStudio: { StudioNavigation.openInStudio($0, shell: shell) })
                    }
                } else {
                    Button("Retry save") { Task { await persist(result.id) } }
                    Text(result.saveError ?? "Not saved").foregroundStyle(.orange).lineLimit(2)
                }
                Spacer()
                Button {
                    editImage(result)
                } label: {
                    Label("Edit", systemImage: "wand.and.stars")
                }
                .help("Use this image as a reference and describe the changes")
                Button("Export…") { exportImage(result) }
            }.font(.caption)
        }
        .padding(12)
        .background(.orbSurface(0.035), in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).stroke(.orbSurface(0.07), lineWidth: 0.5) }
    }

    // MARK: Actions

    private var canGenerate: Bool {
        // Options are filtered through the endpoint list, so wait for it.
        !endpointLookup.isInFlight
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !selectedModelId.isEmpty && pendingImages + imageCount <= Self.maxPendingImages
            && KeychainManager.hasAPIKey && capabilities.referenceError(count: referenceURLs.count) == nil
            && (referenceURLs.isEmpty || selectedImageModel?.architecture?.takesReferenceImages == true)
    }

    private var selectedImageModel: ImageGenModel? {
        service.models.first { $0.id == selectedModelId }
    }

    /// Per-image endpoint pricing × count (STUDIO-12): the pinned provider,
    /// or a min–max range across every endpoint when unpinned.
    private var costEstimate: StudioCostEstimate? {
        let pricing = selectedEndpoint.map { [$0.pricing] } ?? endpoints.map(\.pricing)
        return StudioCostEstimate.images(
            endpoints: pricing, count: imageCount,
            variant: resolution == "auto" ? nil : resolution)
    }

    private var costLine: String {
        if let costEstimate {
            return "\(costEstimate.label). The actual charge is reported after generation."
        }
        return endpoints.isEmpty
            ? "Price unknown until the model's endpoints load."
            : "Price not listed per image for this model; the actual charge is reported after generation."
    }

    private var pinOptions: [ImageModelEndpoint] {
        endpoints.filter { candidate in endpoints.filter { $0.providerSlug == candidate.providerSlug }.count == 1 }
    }

    private var capabilities: ImageStudioCapabilities {
        ImageStudioCapabilities(endpoints: endpoints, pinnedSlug: selectedProviderSlug.isEmpty ? nil : selectedProviderSlug)
    }

    private var selectedEndpoint: ImageModelEndpoint? {
        guard let slug = capabilities.pinnedSlug else { return nil }
        return endpoints.first { $0.providerSlug == slug }
    }

    private func supports(_ parameter: String) -> Bool { capabilities.supports(parameter) }
    private var maximumCount: Int { capabilities.maximumCount }
    private func options(_ parameter: String) -> [String] { capabilities.options(parameter) }

    private func chooseReferences() {
        let panel = NSOpenPanel()
        panel.title = "Reference Images"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = StudioDropFilter.imageTypes
        if panel.runModal() == .OK { referenceURLs.append(contentsOf: panel.urls.filter { !referenceURLs.contains($0) }) }
    }

    /// Adds dropped images, de-duplicated and within the reference limit (STUDIO-14).
    private func dropReferences(_ urls: [URL]) {
        guard selectedImageModel?.architecture?.takesReferenceImages == true else {
            errorMessage = "This model does not accept reference images."
            return
        }
        let merged = StudioDropFilter.merge(urls, into: referenceURLs, limit: capabilities.referenceLimit ?? 16)
        referenceURLs = merged.urls
        if merged.refused > 0 {
            errorMessage = "Added up to the reference limit; \(merged.refused) image\(merged.refused == 1 ? " was" : "s were") not added."
        }
    }

    /// Reads and encodes references off the main actor (STUDIO-10).
    private func referenceDataURLs() async throws -> [String]? {
        guard !referenceURLs.isEmpty else { return nil }
        if let warning = capabilities.referenceError(count: referenceURLs.count) {
            throw MediaStudioImageFile.Failure.invalid(warning)
        }
        return try await MediaStudioImageFile.dataURLsOffMain(referenceURLs)
    }

    /// Cancels every image run in flight (overlapping runs included).
    private func cancelRun() {
        for task in runTasks.values { task.cancel() }
    }

    private func generate() {
        guard canGenerate else { return }
        errorMessage = nil
        runSummary = nil
        let modelId = selectedModelId
        let promptText = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let total = imageCount
        // Providers cap `n` per request; split into concurrent requests so
        // any count works. Endpoints without `n` get one image per request.
        let chunks = ImageGallery.chunks(total: total, perRequest: maximumCount)
        pendingImages += total
        // Overlapping runs are tracked by ID so Cancel stops all of them.
        let runID = UUID()
        runTasks[runID] = Task {
            defer { runTasks[runID] = nil }
            var base: ImageGenRequest
            do {
                let takesReferences = service.models.first(where: { $0.id == modelId })?.architecture?.takesReferenceImages == true
                let references = takesReferences ? try await referenceDataURLs() : nil
                base = ImageGenRequest(model: modelId, prompt: promptText)
                base.aspectRatio = options("aspect_ratio").contains(aspectRatio) && aspectRatio != "auto" ? aspectRatio : nil
                base.resolution = options("resolution").contains(resolution) && resolution != "auto" ? resolution : nil
                base.quality = options("quality").contains(quality) && quality != "auto" ? quality : nil
                if supports("seed"), !seedText.trimmingCharacters(in: .whitespaces).isEmpty {
                    guard let seed = Int(seedText.trimmingCharacters(in: .whitespaces)) else {
                        throw MediaStudioImageFile.Failure.invalid("Seed must be a whole number.")
                    }
                    base.seed = seed
                }
                if let slug = capabilities.pinnedSlug {
                    base.provider = ImageGenerationProviderPreferences(only: [slug], allowFallbacks: false)
                }
                base.inputReferences = references
            } catch {
                pendingImages -= total
                errorMessage = error.localizedDescription
                return
            }
            let template = base
            // Each split request gets its own seed; a shared one would return
            // (and bill for) the same images once per request.
            let seeds = ImageGallery.chunkSeeds(base: template.seed, chunks: chunks)
            var summary = ImageRunSummary(requested: total)
            // Child results carry only Sendable values (images + the cost).
            // The child closure stays nonisolated: `generateWithUsage` is
            // main-actor isolated, so the request still runs on the main
            // actor (an explicit `@MainActor` child closure here trips a
            // Swift 6.4 region-isolation checker bug).
            await withTaskGroup(of: (Int, Result<(images: [ChatImageAttachment], cost: Double?), Error>).self) { group in
                for (size, seed) in zip(chunks, seeds) {
                    group.addTask {
                        var request = template
                        request.n = size > 1 ? size : nil
                        request.seed = seed
                        do {
                            let output = try await service.generateWithUsage(request)
                            return (size, .success((output.images, output.usage?.cost)))
                        } catch {
                            return (size, .failure(error))
                        }
                    }
                }
                for await (size, outcome) in group {
                    pendingImages -= size
                    switch outcome {
                    case .success(let output):
                        totalCost += output.cost ?? 0
                        summary.delivered += output.images.count
                        for attachment in output.images {
                            let result = GeneratedImage(attachment: attachment, modelId: modelId)
                            results.insert(result, at: 0)
                            await persist(result.id)
                        }
                    case .failure(let error):
                        if error is CancellationError || Task.isCancelled {
                            summary.cancelled += size
                        } else {
                            summary.recordFailure(error.localizedDescription, images: size)
                        }
                    }
                }
            }
            runSummary = summary.text
            if summary.delivered > 0 {
                promptHistory.record(promptText)
                promptHistoryRevision += 1
                StudioNotifier.shared.finished(
                    section: SidebarSection.images.rawValue,
                    title: "Images ready", body: "\(summary.delivered) image\(summary.delivered == 1 ? "" : "s") generated with \(shortModelName(modelId)).")
            }
        }
    }

    private func persist(_ id: UUID) async {
        guard let index = results.firstIndex(where: { $0.id == id }), results[index].savedID == nil else { return }
        let result = results[index]
        guard let data = result.attachment.inlineData else {
            results[index].saveError = "Response did not contain decodable image bytes."
            return
        }
        do {
            let creation = try await saved.save(
                data, mimeType: result.attachment.mimeType,
                kind: .image, modelID: result.modelId, prompt: result.attachment.prompt)
            if let current = results.firstIndex(where: { $0.id == id }) {
                results[current].savedID = creation.id
                results[current].saveError = nil
            }
        } catch {
            if let current = results.firstIndex(where: { $0.id == id }) { results[current].saveError = error.localizedDescription }
        }
    }

    /// Scratch folder for edit references (only ever holds copies).
    static var editReferenceDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("orb-edit-references", isDirectory: true)
    }

    /// Removes edit-reference copies no longer selected as references.
    static func cleanEditReferences(keeping keep: [URL] = []) {
        let fm = FileManager.default
        let keepPaths = Set(keep.map { $0.standardizedFileURL.path })
        guard let entries = try? fm.contentsOfDirectory(at: editReferenceDirectory, includingPropertiesForKeys: nil) else { return }
        for entry in entries where !keepPaths.contains(entry.standardizedFileURL.path) {
            try? fm.removeItem(at: entry)
        }
    }

    /// Picks a model that accepts references, preferring the original one.
    private func selectReferenceCapableModel(preferring modelID: String) -> Bool {
        guard selectedImageModel?.architecture?.takesReferenceImages != true else { return true }
        let original = service.models.first { $0.id == modelID && $0.architecture?.takesReferenceImages == true }
        guard let target = original ?? service.models.first(where: { $0.architecture?.takesReferenceImages == true }) else {
            errorMessage = "No available image model accepts reference images."
            return false
        }
        selectedModelId = target.id
        return true
    }

    private func useAsReference(write: (URL) throws -> Void, name: String) {
        do {
            let dir = Self.editReferenceDirectory
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            Self.cleanEditReferences()
            let url = dir.appendingPathComponent(name)
            try write(url)
            referenceURLs = [url]
            errorMessage = nil
        } catch {
            errorMessage = "Could not prepare the image for editing: \(error.localizedDescription)"
        }
    }

    /// Loads an existing image as the reference for an image-to-image edit.
    private func editImage(_ result: GeneratedImage) {
        guard let data = result.attachment.inlineData else { errorMessage = "Image bytes are unavailable."; return }
        guard selectReferenceCapableModel(preferring: result.modelId) else { return }
        useAsReference(
            write: { try data.write(to: $0, options: .atomic) },
            name: "edit-\(result.id.uuidString.prefix(8)).\(result.attachment.fileExtension)")
    }

    /// Uses a saved image (copied from its stored file) as an edit reference.
    private func editSaved(_ creation: SavedCreation) {
        guard selectReferenceCapableModel(preferring: creation.modelID) else { return }
        useAsReference(
            write: { url in
                try FileManager.default.copyItem(at: try saved.fileURL(for: creation), to: url)
            }, name: "edit-\(creation.id.uuidString.prefix(8)).\(creationExtension(creation))")
    }

    private func exportImage(_ result: GeneratedImage) {
        guard let data = result.attachment.inlineData else { errorMessage = "Image bytes are unavailable."; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orb-image.\(result.attachment.fileExtension)"
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                do { try saved.export(data: data, to: url) } catch { errorMessage = "Export failed: \(error.localizedDescription)" }
            }
        }
    }

}

/// Animated stand-in shown in the gallery while an image is being generated.
struct ImageGeneratingPlaceholder: View {
    let accent: Color
    private let start = Date()

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSince(start)
            let sweep = CGFloat((t.truncatingRemainder(dividingBy: 1.8)) / 1.8)
            let pulse = 0.5 + 0.5 * sin(t * 2.6)
            VStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(accent.opacity(0.06 + 0.04 * pulse))
                    GeometryReader { geo in
                        LinearGradient(
                            colors: [.clear, accent.opacity(0.28), .clear],
                            startPoint: .leading, endPoint: .trailing
                        )
                        .frame(width: geo.size.width * 0.5)
                        .offset(x: -geo.size.width * 0.5 + sweep * geo.size.width * 1.5)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    VStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .orbFont(size: 28, weight: .medium)
                            .foregroundStyle(accent)
                            .scaleEffect(0.9 + 0.2 * pulse)
                            .opacity(0.6 + 0.4 * pulse)
                        Text("Generating…")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .overlay { RoundedRectangle(cornerRadius: 12).stroke(accent.opacity(0.25 + 0.2 * pulse), lineWidth: 1) }
            }
            .padding(12)
            .background(.orbSurface(0.035), in: RoundedRectangle(cornerRadius: 14))
        }
        .accessibilityLabel("Generating image")
    }
}

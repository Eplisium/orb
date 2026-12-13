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

    @StudioState("ImagesView.selectedModelId.intent") private var modelIntent = StudioModelIntent()
    @State private var rates: [String: String] = [:]
    @StudioState("ImagesView.savingIDs") private var savingIDs = Set<UUID>()

    var body: some View {
        StudioScaffold {
            controlsColumn
        } footer: {
            footer
        } results: {
            galleryColumn
                .safeAreaInset(edge: .top, spacing: 0) {
                    if pendingImages > 0 {
                        StudioRunStatus("\(pendingImages) remaining", detail: "Images appear as they finish. Cancel stops waiting, not billing.")
                    }
                }
        }
        .onChange(of: StudioHandoff.shared.pending?.id, initial: true) { _, _ in
            if let id = StudioHandoff.shared.take(for: .images) { modelIntent.request(id) }
        }
        .task(id: modelIntent.loadID) { await loadModels() }
        .task(id: selectedImageModel?.id) {
            guard let requested = selectedImageModel?.id else { return }
            if configuredModelId != requested {
                configuredModelId = requested
                endpoints = []
                endpointError = nil
                let o = PresetReset.imageOptions(afterChangingTo: requested, pending: pendingPreset)
                if o == .defaults { pendingPreset = nil }
                aspectRatio = o.aspect
                resolution = o.resolution
                quality = o.quality
                imageCount = o.count
                selectedProviderSlug = o.provider
            }
            if endpoints.isEmpty || endpointError != nil { await loadEndpoints(requested) }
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

    private func loadModels(force: Bool = false) async {
        await service.fetchModels(force: force)
        guard !Task.isCancelled else { return }
        selectedModelId = modelIntent.resolve(current: selectedModelId, ids: service.models.map(\.id))
    }

    private func loadEndpoints(_ requested: String) async {
        guard selectedImageModel?.id == requested else { return }
        endpointError = nil
        rates[requested] = nil
        let lookup = endpointLookup.begin()
        let outcome: Result<[ImageModelEndpoint], Error>
        do { outcome = .success(try await service.fetchImageModelEndpoints(modelID: requested)) } catch { outcome = .failure(error) }
        // A quick model switch supersedes this lookup: its endpoints are
        // stale and its cancellation is not a failure worth a banner.
        guard endpointLookup.finish(lookup), !Task.isCancelled, selectedModelId == requested else { return }
        switch outcome {
        case .success(let fetched):
            endpoints = fetched
            rates[requested] = StudioModelOption.imageRate(fetched) ?? "Price not listed"
        case .failure(let error):
            if !(error is CancellationError) { endpointError = error.localizedDescription }
        }
    }

    @ViewBuilder private var controlsColumn: some View {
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
                    if !v.model.isEmpty {
                        guard service.models.contains(where: { $0.id == v.model }) else {
                            errorMessage = "The preset model is unavailable. Choose another model."
                            return
                        }
                        modelIntent.clear()
                    }
                    pendingPreset = v
                    if !v.model.isEmpty { selectedModelId = v.model }
                    imageCount = v.count; aspectRatio = v.aspect
                    resolution = v.resolution; quality = v.quality
                    selectedProviderSlug = v.provider
                })
        }

        modelPicker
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

        StudioAspectPicker(options: options("aspect_ratio"), selection: $aspectRatio)
        Stepper(value: $imageCount, in: 1...Self.maxImagesPerRun) {
            Text(imageCount == 1 ? "1 image" : "\(imageCount) images").monospacedDigit()
        }
        if selectedImageModel?.architecture?.takesReferenceImages == true || !referenceURLs.isEmpty {
            referenceRow
        }
        if !referenceURLs.isEmpty && selectedImageModel?.architecture?.takesReferenceImages != true {
            Text("This model does not accept reference images. Remove them before generating.")
                .font(.caption).foregroundStyle(.orange)
        }
        if let warning = capabilities.referenceError(count: referenceURLs.count) {
            Text(warning).font(.caption).foregroundStyle(.orange)
        }
        if let endpointError {
            StudioNotice(text: "Only defaults are available. \(ErrorCopy.fragment(endpointError))", tone: .warning)
            Button("Retry options and rates") { Task { await loadEndpoints(selectedModelId) } }
                .disabled(endpointLookup.isInFlight)
        }
        if !selectedProviderSlug.isEmpty && selectedEndpoint == nil && !endpointLookup.isInFlight {
            StudioNotice(text: "Pinned provider unavailable. Choose another route before generating.", tone: .warning)
            Button("Use automatic routing") { selectedProviderSlug = "" }
        }
        StudioAdvanced("\(selectedEndpoint?.providerName ?? "Auto routing") · \(resolution) resolution · \(quality) quality") {
            StudioGrid {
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
            if !endpoints.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    StudioLabel("Provider Routing")
                    Picker("Provider", selection: $selectedProviderSlug) {
                        Text("Automatic routing").tag("")
                        ForEach(pinOptions, id: \.providerSlug) { endpoint in
                            Text(endpoint.providerName).tag(endpoint.providerSlug)
                        }
                    }.labelsHidden()
                    if let selectedEndpoint {
                        Text("Pinned to \(selectedEndpoint.providerName). Fallback disabled.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        StudioNotice(text: "Automatic routing uses options common to all endpoints.")
                    }
                }
            }
            if let endpoint = selectedEndpoint, !endpoint.pricing.isEmpty {
                Text(
                    "\(endpoint.providerName) advertised rates (actual charge may vary): "
                        + endpoint.pricing.map { "\($0.billable): $\(String(format: "%.4f", $0.costUSD))/\($0.unit)\($0.variant.map { " (\($0))" } ?? "")" }
                        .joined(separator: " · ")
                )
                .font(ORBFont.caption).foregroundStyle(.secondary)
            } else if !endpoints.isEmpty {
                Text("Provider rates differ; pin a provider to inspect its advertised pricing. Actual charge is reported after generation.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var footer: some View {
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
            title: "Generate", busyTitle: canGenerate ? "Generate another batch" : "Generating…", isBusy: pendingImages > 0,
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

    private var modelPicker: some View {
        StudioModelPicker(
            selection: $selectedModelId, intent: $modelIntent,
            options: service.models.map { model in
                let rate =
                    model.id == configuredModelId && !endpoints.isEmpty
                    ? StudioModelOption.imageRate(endpoints) ?? "Price not listed" : rates[model.id]
                return .image(model, rate: rate)
            },
            loading: service.isLoadingModels, error: service.modelsError,
            retry: { await loadModels(force: true) })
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
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 330), spacing: 14)], spacing: 14) {
                        if pendingImages > 0 && session.isEmpty {
                            ImageGeneratingPlaceholder(accent: accent)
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
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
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
        StudioFramingGuide(
            aspect: aspectRatio, icon: "photo", title: "Image preview",
            hint: "Describe the subject, light and composition. Finished images appear here and in your Library.",
            example: prompt.isEmpty
                ? {
                    prompt = "A red canoe on a misty lake at sunrise, pine silhouettes mirrored in the water, soft film grain."
                } : nil)
    }

    /// Lightweight card for an older saved image: lazy downsampled thumbnail
    /// from the stored file — no full decode, base64, or checksum pass.
    private func savedCard(_ creation: SavedCreation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LibraryThumbnail(creation: creation, store: saved, maxPixel: 800)
                .frame(maxWidth: .infinity).frame(height: 220)
                .background(.orbSurface(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .onTapGesture { CreationActions.perform(.open, creation, in: saved) { errorMessage = $0 } }
                .accessibilityLabel("Open image")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { CreationActions.perform(.open, creation, in: saved) { errorMessage = $0 } }
                .help("Open")
                .creationDrag(creation, store: saved)
            HStack(spacing: 6) {
                Button("Edit") { editSaved(creation) }.buttonStyle(.link)
                if let text = creation.prompt, !text.isEmpty {
                    Button("Reuse prompt") { prompt = text }.buttonStyle(.link).help(text)
                }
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
            if let savedCreation {
                StudioImagePreview(attachment: result.attachment).creationDrag(savedCreation, store: saved)
            } else {
                StudioImagePreview(attachment: result.attachment)
            }
            if let original = result.attachment.prompt, !original.isEmpty {
                Text(original).lineLimit(3).textSelection(.enabled).help(original)
                HStack {
                    Button("Reuse prompt") { prompt = original }
                    Button("Copy prompt") { AppToasts.copy(original, what: "Prompt") }
                }.buttonStyle(.link).font(ORBFont.caption)
            }
            Text(result.modelId).font(ORBFont.caption).foregroundStyle(.secondary).lineLimit(1)
            if let reason = result.saveError {
                StudioNotice(text: reason, tone: .warning)
            }
            HStack {
                if let savedCreation {
                    Button("View in Library") { showLibrary(savedCreation.id) }.buttonStyle(.link)
                    CreationActionsMenu(
                        creation: savedCreation, store: saved, onError: { errorMessage = $0 },
                        openInStudio: { StudioNavigation.openInStudio($0, shell: shell) })
                } else if savingIDs.contains(result.id) {
                    ProgressView().controlSize(.small).accessibilityLabel("Saving image")
                } else {
                    Button("Retry save") { Task { await persist(result.id) } }
                }
                Spacer(minLength: 0)
                Button("Edit") { editImage(result) }.help("Use this image as a reference")
                Button("Export…") { exportImage(result) }
            }.controlSize(.small).font(ORBFont.caption)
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
            && !service.isLoadingModels && configuredModelId == selectedModelId
            && modelIntent.permits(selectedModelId, ids: service.models.map(\.id))
            && (selectedProviderSlug.isEmpty || selectedEndpoint != nil)
            && pendingImages + imageCount <= Self.maxPendingImages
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
        guard selectedImageModel != nil, configuredModelId == selectedModelId, modelIntent.requestedID == nil else {
            return "Choose an available model for an estimate."
        }
        if endpointError != nil { return "Endpoint pricing unavailable. Retry options and rates to check the price." }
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
        // Freeze all paid parameters before yielding for reference reads. Editing
        // another draft while this one encodes must not change provider or price.
        let referenceURLs = self.referenceURLs
        func referenceDataURLs() async throws -> [String]? {
            guard !referenceURLs.isEmpty else { return nil }
            return try await MediaStudioImageFile.dataURLsOffMain(referenceURLs)
        }
        var base = ImageGenRequest(model: modelId, prompt: promptText)
        base.aspectRatio = options("aspect_ratio").contains(aspectRatio) && aspectRatio != "auto" ? aspectRatio : nil
        base.resolution = options("resolution").contains(resolution) && resolution != "auto" ? resolution : nil
        base.quality = options("quality").contains(quality) && quality != "auto" ? quality : nil
        if supports("seed"), !seedText.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let seed = Int(seedText.trimmingCharacters(in: .whitespaces)) else {
                errorMessage = "Seed must be a whole number."
                return
            }
            base.seed = seed
        }
        if let slug = capabilities.pinnedSlug {
            base.provider = ImageGenerationProviderPreferences(only: [slug], allowFallbacks: false)
        }
        let draft = base
        pendingImages += total
        // Overlapping runs are tracked by ID so Cancel stops all of them.
        let runID = UUID()
        runTasks[runID] = Task {
            defer { runTasks[runID] = nil }
            var base = draft
            do {
                base.inputReferences = try await referenceDataURLs()
                try Task.checkCancellation()
                guard service.models.contains(where: { $0.id == modelId }) else {
                    throw MediaStudioImageFile.Failure.invalid("This image model is no longer available.")
                }
            } catch is CancellationError {
                pendingImages -= total
                return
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
        guard savingIDs.insert(id).inserted else { return }
        defer { savingIDs.remove(id) }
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
        modelIntent.clear()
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

private struct StudioImagePreview: View {
    let attachment: ChatImageAttachment
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Button {
                    FullScreenImageViewer.shared.show(image)
                } label: {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 550)
                        .clipShape(RoundedRectangle(cornerRadius: ORBMetrics.radiusMD))
                }
                .buttonStyle(.plain).accessibilityLabel("Open image full screen").help("View full screen")
            } else if failed {
                Button("Retry preview") { Task { await load() } }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 160)
            }
        }
        .task(id: attachment.id) { await load() }
    }

    private func load() async {
        failed = false
        image = await AssistantImageLoader.load(attachment)
        failed = image == nil
    }
}

/// A single lightweight placeholder, even for overlapping batches.
private struct ImageGeneratingPlaceholder: View {
    let accent: Color
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled").font(ORBFont.title).foregroundStyle(accent)
            Text("Waiting for the first image…").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 240)
        .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }
}

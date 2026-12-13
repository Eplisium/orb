import AVFoundation
import AppKit
import ORBCore
import ORBDesign
import SwiftUI
import UniformTypeIdentifiers

/// Catalog absence is not the same as a model explicitly lacking a capability.
enum CatalogCapability: Equatable {
    case unknown, supported, unsupported

    static func voice(for model: GenerateCatalogModel?) -> Self {
        guard let voices = model?.supportedVoices else { return .unknown }
        return voices.isEmpty ? .unsupported : .supported
    }
}

@MainActor
@Observable final class ModalityModelChoices {
    private(set) var models: [GenerateCatalogModel] = []
    private(set) var isLoading = false
    private(set) var error: String?
    private let catalog: GenerateModelCatalog
    /// Discovery belongs to this model, not to a transient SwiftUI task.
    private var loadTask: Task<Void, Never>?
    private var loadingModality: String?
    /// Modality of the last load, so a network failure can offer Retry.
    private(set) var lastModality: String?
    @ObservationIgnored private var freshness = CatalogFreshness()
    @ObservationIgnored private var loadedModality: String?
    /// The clock `freshness` reads. Replaced in tests.
    @ObservationIgnored var clock: () -> ContinuousClock.Instant = { .now }
    init(catalog: GenerateModelCatalog? = nil) { self.catalog = catalog ?? GenerateModelCatalog() }

    /// Loads the models of `modality`. A list loaded for the same modality
    /// within `CatalogFreshness.lifetime` is kept unless `force` asks again.
    func load(_ modality: String, force: Bool = false) async {
        // Each view uses a dedicated instance per modality. If another caller
        // requests a different modality, serialize it rather than sharing the
        // wrong catalog or allowing an older response to overwrite it.
        while let task = loadTask {
            let sameModality = loadingModality == modality
            await task.value
            if sameModality { return }
        }
        if !force, loadedModality == modality, !models.isEmpty, freshness.isFresh(at: clock()) { return }
        isLoading = true
        loadingModality = modality
        lastModality = modality
        error = nil
        let task = Task { @MainActor in
            defer {
                isLoading = false
                loadingModality = nil
                loadTask = nil
            }
            do {
                // The general catalog includes :batch transcription variants.
                // None of the interactive studios submits a batch job.
                models = try await catalog.fetch(outputModalities: [modality]).filter { !$0.id.hasSuffix(":batch") }
                loadedModality = modality
                freshness.markLoaded(at: clock())
            } catch is CancellationError {} catch {
                self.error = error.localizedDescription
                freshness.invalidate()
            }
        }
        loadTask = task
        await task.value
    }

    /// Re-runs discovery after a genuine failure (V-2: discovery is public,
    /// so this is a network retry, not a key prompt).
    func retry() async {
        guard let lastModality, !isLoading else { return }
        await load(lastModality, force: true)
    }

    var status: String? {
        if isLoading { return "Discovering models…" }
        if let error {
            return "Model discovery unavailable: \(ErrorCopy.fragment(error)). Enter a model ID manually."
        }
        if models.isEmpty { return "No models listed for this modality. Enter a model ID manually." }
        return nil
    }

    func preferredID(current: String) -> String {
        if models.contains(where: { $0.id == current }) { return current }
        return models.first?.id ?? current
    }
}

struct ModalityModelField: View {
    let title: String
    @Binding var modelID: String
    let choices: ModalityModelChoices
    @State private var showsManual = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            StudioLabel(title)
            if !choices.models.isEmpty {
                Picker("Discovered models", selection: $modelID) {
                    if !choices.models.contains(where: { $0.id == modelID }) {
                        Text("Custom: \(modelID.isEmpty ? "enter below" : modelID)").tag(modelID)
                    }
                    ForEach(choices.models) { model in
                        Text(model.name).tag(model.id)
                    }
                }
                .labelsHidden()
                .accessibilityLabel(title)
            }
            if showsManual || choices.models.isEmpty {
                TextField("Model ID (manual fallback)", text: $modelID)
                    .textFieldStyle(.roundedBorder)
                    .orbFont(.footnote, design: .monospaced)
                    .accessibilityLabel("\(title), manual model ID")
            } else {
                HStack(spacing: 6) {
                    Text(modelID).orbFont(.caption, design: .monospaced)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(modelID)
                    Spacer(minLength: 0)
                    Button("Enter ID manually") { showsManual = true }
                        .buttonStyle(.link).orbFont(.caption)
                }
            }
            if let status = choices.status {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(status).orbFont(.caption).foregroundStyle(choices.error == nil ? ORBTheme.textSecondary : ORBTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    if choices.error != nil {
                        Button("Retry") { Task { await choices.retry() } }
                            .buttonStyle(.link).orbFont(.caption)
                    }
                }
            }
        }
    }
}

/// Wording helpers for error text embedded in a longer sentence.
enum ErrorCopy {
    /// Error text ready to be followed by ". Next sentence": surrounding
    /// whitespace and its own trailing full stops are removed, so the result
    /// never reads "…first.. Enter a model ID manually."
    static func fragment(_ message: String) -> String {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(".") {
            text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }
}

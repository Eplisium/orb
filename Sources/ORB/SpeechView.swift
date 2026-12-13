import AVFoundation
import AppKit
import ORBCore
import ORBDesign
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Speech studio (TTS + STT)

struct SpeechView: View {
    private var service = StudioServices.shared.speech
    @StudioState("SpeechView.speechModels") private var speechModels = ModalityModelChoices()
    @StudioState("SpeechView.transcriptionModels") private var transcriptionModels = ModalityModelChoices()
    private var creations = SavedCreationsStore.shared
    @StudioState("SpeechView.mode") private var mode: Mode = .tts
    @StudioState("SpeechView.text") private var text = ""
    @StudioState("SpeechView.voice") private var voice = ""
    @StudioState("SpeechView.speed") private var speed = 1.0
    @StudioState("SpeechView.audioFormat") private var audioFormat = "mp3"
    @StudioState("SpeechView.language") private var language = ""
    @StudioState("SpeechView.transcriptionFormat") private var transcriptionFormat = "json"
    @StudioState("SpeechView.timestampMode") private var timestampMode = "none"
    @StudioState("SpeechView.lastTranscription") private var lastTranscription: TranscriptionResponse? = nil
    @StudioState("SpeechView.pendingTranscript") private var pendingTranscript: (data: Data, mime: String, model: String, filename: String)? = nil
    @StudioState("SpeechView.errorMessage") private var errorMessage: String? = nil
    @StudioState("SpeechView.transcript") private var transcript = ""
    @StudioState("SpeechView.selectedAudioURL") private var selectedAudioURL: URL? = nil
    @StudioState("SpeechView.lastAudio") private var lastAudio: SavedCreation? = nil
    @StudioState("SpeechView.pendingAudio") private var pendingAudio: (data: Data, mimeType: String, modelID: String, prompt: String)? = nil
    @StudioState("SpeechView.isSaving") private var isSaving = false
    /// One player per studio: stopped when the page is left (STUDIO-8).
    @StudioState("SpeechView.playback") private var playback = StudioAudioPlayback()
    @StudioState("SpeechView.promptHistoryRevision") private var promptHistoryRevision = 0
    // periphery:ignore - storage for a $binding; Periphery misses projected-value reads
    @State private var audioDropTargeted = false
    @Environment(ShellController.self) private var shell
    private let promptHistory = StudioPromptHistory(studio: .speech)

    enum Mode: String, CaseIterable {
        case tts = "Text → Speech"
        case stt = "Speech → Text"
    }

    private let accent = ORBTheme.accent
    @StudioState("SpeechView.modelId") private var modelId = ""

    @StudioState("SpeechView.transcriptionId") private var transcriptionId = ""
    @StudioState("SpeechView.modelId.intent") private var speechIntent = StudioModelIntent()
    @StudioState("SpeechView.transcriptionId.intent") private var transcriptionIntent = StudioModelIntent()
    @StudioState("SpeechView.stage") private var stage: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            // Shared scaffold (V-3): controls + pinned action left, history right.
            StudioScaffold {
                if mode == .tts { ttsControls } else { sttControls }
            } footer: {
                footer
            } results: {
                historyPane
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if let stage {
                            StudioRunStatus(isSaving ? "Saving to Library…" : stage, detail: "You can leave this page while ORB finishes.")
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: StudioHandoff.shared.pending?.id, initial: true) { _, _ in
            if let id = StudioHandoff.shared.take(for: .speech) {
                speechIntent.request(id)
                mode = .tts
            } else if let id = StudioHandoff.shared.take(for: .transcription) {
                transcriptionIntent.request(id)
                mode = .stt
            }
        }
        .task(id: mode == .tts ? speechIntent.loadID : transcriptionIntent.loadID) { await discoverMode() }
        .onDisappear { playback.stop() }
        .onChange(of: mode) { _, _ in playback.stop() }
        .onChange(of: modelId) { _, _ in
            if selectedSpeechModel?.supportedVoices?.contains(voice) != true { voice = "" }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            StudioHeader(
                title: "Speech", subtitle: "Synthesize voices · transcribe audio",
                icon: "speaker.wave.2.fill", accent: accent
            ) {
                StudioPresetMenu(
                    studio: .speech,
                    isApplicable: { SpeechPresetValues($0).mode == (mode == .tts ? "tts" : "stt") },
                    snapshot: {
                        StudioPreset.speechSettings(
                            mode: mode == .tts ? "tts" : "stt", model: mode == .tts ? modelId : transcriptionId, voice: voice,
                            speed: speed, format: audioFormat, language: language,
                            transcriptionFormat: transcriptionFormat, timestamps: timestampMode)
                    },
                    apply: { preset in
                        let v = SpeechPresetValues(preset)
                        if !v.model.isEmpty {
                            let choices = mode == .tts ? speechModels : transcriptionModels
                            guard choices.models.contains(where: { $0.id == v.model }) else {
                                errorMessage = "This preset’s model isn’t available for \(mode.rawValue)."
                                return
                            }
                            if mode == .tts {
                                speechIntent.clear()
                                modelId = v.model
                            } else {
                                transcriptionIntent.clear()
                                transcriptionId = v.model
                            }
                        }
                        if mode == .tts {
                            voice = v.voice; speed = v.speed; audioFormat = v.format
                        } else {
                            language = v.language; transcriptionFormat = v.transcriptionFormat; timestampMode = v.timestamps
                        }
                    })
            }
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background(.ultraThinMaterial.opacity(0.45))
    }

    // MARK: Footer (pinned primary action; errors first — STUDIO-2)

    @ViewBuilder private var footer: some View {
        if let errorMessage {
            PlaygroundErrorBanner(message: errorMessage) { self.errorMessage = nil }
        }
        if mode == .tts {
            if let pendingAudio, !isSaving && stage == nil {
                StudioSaveRecovery(
                    item: "audio", retry: { await savePendingAudio() },
                    discard: {
                        self.pendingAudio = nil
                        errorMessage = nil
                    })
                Button("Export audio…") { exportPendingAudio(pendingAudio.data, mimeType: pendingAudio.mimeType) }
            }
            StudioPrimaryButton(
                title: "Synthesize", busyTitle: isSaving ? "Saving…" : stage,
                isBusy: stage != nil || isSaving,
                isEnabled: canSynthesize, accent: accent, action: synthesize
            )
            .keyboardShortcut(.return, modifiers: .command)
            Text(speechCostLine)
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            if let pendingTranscript, !isSaving && stage == nil {
                StudioSaveRecovery(
                    item: "transcript", retry: { await saveTranscript(pendingTranscript) },
                    discard: {
                        self.pendingTranscript = nil
                        errorMessage = nil
                    })
            }
            StudioPrimaryButton(
                title: "Transcribe", busyTitle: isSaving ? "Saving…" : stage,
                isBusy: stage != nil || isSaving,
                isEnabled: canTranscribe, accent: accent, action: transcribe
            )
            .keyboardShortcut(.return, modifiers: .command)
            Text("Billed per request; the charge is shown with the transcript.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// Per-character estimate from catalog pricing (STUDIO-12).
    private var speechCostLine: String {
        let characters = text.trimmingCharacters(in: .whitespacesAndNewlines).count
        guard characters > 0 else { return "Enter text to estimate the cost. Audio is saved to the Library." }
        if let estimate = StudioCostEstimate.speech(promptPrice: selectedSpeechModel?.pricing?.prompt, characters: characters) {
            return "\(estimate.label). Audio is saved to the Library first; export is optional."
        }
        return "Price unknown for this model. Audio is saved to the Library first; export is optional."
    }

    // MARK: TTS

    @ViewBuilder private var ttsControls: some View {
        StudioModelPicker(
            selection: $modelId, intent: $speechIntent,
            options: speechModels.models.map { .catalog($0, kind: .speech) },
            loading: speechModels.isLoading, error: speechModels.error,
            retry: { await discoverMode(force: true) })
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                StudioLabel("Text")
                Spacer(minLength: 0)
                StudioPromptHistoryMenu(
                    history: promptHistory, onPick: { text = $0 },
                    revision: promptHistoryRevision)
            }
            StudioPromptEditor(
                text: $text, placeholder: "Type what you want spoken…",
                accessibilityLabel: "Speech text", height: 198)
        }
        if let model = selectedSpeechModel, let voices = model.supportedVoices, !voices.isEmpty {
            StudioField("Voice") {
                Picker("Voice", selection: $voice) {
                    Text("Provider default").tag("")
                    ForEach(voices, id: \.self) { Text($0).tag($0) }
                }.labelsHidden()
            }
        }
        if selectedSpeechModel?.supportedVoices?.isEmpty != false,
            CatalogCapability.voice(for: selectedSpeechModel) == .unknown
        {
            StudioNotice(text: "Voice support is unknown for this model; using provider default.")
        }
        StudioAdvanced(audioFormat.uppercased() + (selectedSpeechModel?.id.hasPrefix("openai/") == true ? String(format: " · %.2f× speed", speed) : "")) {
            StudioField("Format") {
                Picker("Format", selection: $audioFormat) {
                    Text("MP3").tag("mp3")
                    Text("PCM (raw)").tag("pcm")
                }.labelsHidden()
            }
            if audioFormat == "pcm" {
                StudioNotice(text: "Raw PCM has no header, so ORB can't play it. Export it to use in an audio editor.")
            }
            if selectedSpeechModel?.supportedVoices?.isEmpty != false,
                CatalogCapability.voice(for: selectedSpeechModel) == .unknown
            {
                StudioNotice(text: "Voice support is unknown for this model; using provider default.")
            }
            if selectedSpeechModel?.id.hasPrefix("openai/") == true {
                StudioField("Speed \(String(format: "%.2f", speed))×") {
                    Slider(value: $speed, in: 0.25...4.0, step: 0.05)
                }
            }
        }
    }

    private var selectedSpeechModel: GenerateCatalogModel? {
        speechModels.models.first { $0.id == modelId }
    }

    private func discoverMode(force: Bool = false) async {
        let requestedMode = mode
        let choices = requestedMode == .tts ? speechModels : transcriptionModels
        await choices.load(requestedMode == .tts ? "speech" : "transcription", force: force)
        guard !Task.isCancelled, mode == requestedMode else { return }
        let ids = choices.models.map(\.id)
        if mode == .tts {
            modelId = speechIntent.resolve(current: modelId, ids: ids)
        } else {
            transcriptionId = transcriptionIntent.resolve(current: transcriptionId, ids: ids)
        }
    }

    private var canSynthesize: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && mode == .tts && !speechModels.isLoading && stage == nil && pendingAudio == nil
            && speechIntent.permits(modelId, ids: speechModels.models.map(\.id))
            && !service.isWorking && !isSaving && KeychainManager.hasAPIKey
    }

    private func synthesize() {
        guard canSynthesize else { return }
        errorMessage = nil
        lastAudio = nil
        var request = SpeechRequest(model: modelId, input: text)
        let trimmedVoice = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        request.voice =
            CatalogCapability.voice(for: selectedSpeechModel) == .supported && selectedSpeechModel?.supportedVoices?.contains(trimmedVoice) == true
            ? trimmedVoice : nil
        request.responseFormat = audioFormat
        request.speed = selectedSpeechModel?.id.hasPrefix("openai/") == true && speed != 1.0 ? speed : nil
        stage = "Synthesizing speech…"
        Task {
            defer { stage = nil }
            do {
                let (data, contentType) = try await service.synthesize(request)
                let mime =
                    contentType?.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? (request.responseFormat == "pcm" ? "audio/pcm" : "audio/mpeg")
                pendingAudio = (data, mime, request.model, request.input)
                promptHistory.record(request.input)
                promptHistoryRevision += 1
                await savePendingAudio()
                StudioNotifier.shared.finished(section: SidebarSection.speech.rawValue, title: "Speech ready", body: "Your audio was generated.")
            } catch is CancellationError {
                // Leave prior state alone on cancellation.
            } catch {
                await MainActor.run { errorMessage = error.localizedDescription }
            }
        }
    }

    // MARK: History pane (V-3)

    private var history: [SavedCreation] {
        let kind: SavedCreation.Kind = mode == .tts ? .audio : .transcript
        return Array(creations.creations.filter { $0.kind == kind }.prefix(30))
    }

    private var historyPane: some View {
        let items = history
        return Group {
            if stage != nil && items.isEmpty && (mode != .stt || transcript.isEmpty) {
                Color.clear
            } else if mode == .stt && !transcript.isEmpty || !items.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if mode == .stt && !transcript.isEmpty { transcriptResult }
                        if !items.isEmpty {
                            HStack {
                                StudioSectionTitle(mode == .tts ? "Recent audio" : "Recent transcripts")
                                Button("Show all in Library") { StudioNavigation.showInLibrary(nil, shell: shell) }
                                    .font(.caption).buttonStyle(.link)
                            }
                            ForEach(items) { historyRow($0) }
                        }
                    }
                    .padding(20)
                }
            } else {
                StudioEmptyState(
                    icon: mode == .tts ? "waveform" : "text.quote",
                    title: mode == .tts ? "No audio yet" : "No transcripts yet",
                    message: mode == .tts
                        ? "Synthesized speech is saved here and in the Library."
                        : "Choose or drop an audio file, then Transcribe.",
                    accent: accent)
            }
        }
    }

    private func historyRow(_ creation: SavedCreation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(creation.prompt ?? creation.modelID).font(ORBFont.body).lineLimit(4).textSelection(.enabled)
                    Text("\(creation.modelID) · \(creation.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
                Spacer()
                CreationActionsMenu(
                    creation: creation, store: creations, onError: { errorMessage = $0 },
                    openInStudio: { StudioNavigation.openInStudio($0, shell: shell) })
                Button("Export…") { export(creation) }.font(.caption)
            }
            if creation.kind == .audio {
                if let original = creation.prompt, !original.isEmpty {
                    HStack {
                        Button("Reuse text") { text = original }
                        Button("Copy text") { AppToasts.copy(original, what: "Speech text") }
                    }.buttonStyle(.link).font(ORBFont.caption)
                }
                if StudioAudioPlayback.canPlay(mimeType: creation.mimeType) {
                    StudioAudioPlayerBar(creation: creation, store: creations, playback: playback)
                } else {
                    Text("Raw PCM — export to play in an audio editor.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(.orbSurface(lastAudio?.id == creation.id ? 0.07 : 0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: STT

    @ViewBuilder private var sttControls: some View {
        StudioModelPicker(
            selection: $transcriptionId, intent: $transcriptionIntent,
            options: transcriptionModels.models.map { .catalog($0, kind: .transcription) },
            loading: transcriptionModels.isLoading, error: transcriptionModels.error,
            retry: { await discoverMode(force: true) })
        VStack(spacing: 12) {
            Image(systemName: "waveform").font(ORBFont.title).foregroundStyle(accent)
            if let url = selectedAudioURL { Text(url.lastPathComponent).lineLimit(2).truncationMode(.middle) }
            HStack {
                Button(selectedAudioURL == nil ? "Choose audio…" : "Replace…", action: chooseAudio)
                if selectedAudioURL != nil { Button("Clear") { selectedAudioURL = nil } }
            }
            Text("Or drop an audio file here · Up to 100 MB").font(ORBFont.caption).foregroundStyle(.secondary)
        }
        .padding(18).frame(maxWidth: .infinity)
        .background(.orbSurface(0.035), in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).stroke(ORBTheme.stroke, style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
        .studioFileDrop(kind: .audio, isTargeted: $audioDropTargeted) { selectedAudioURL = $0.first }
        StudioAdvanced("\(language.isEmpty ? "Auto-detect language" : language) · \(transcriptionFormat)") {
            StudioField("Language (ISO-639-1, optional)") {
                TextField("auto-detect", text: $language).textFieldStyle(.roundedBorder)
            }
            StudioGrid {
                StudioField("Response") {
                    Picker("Response", selection: $transcriptionFormat) {
                        Text("Text JSON").tag("json")
                        Text("Verbose JSON").tag("verbose_json")
                    }.labelsHidden()
                }
                if transcriptionFormat == "verbose_json" {
                    StudioField("Timestamps") {
                        Picker("Timestamps", selection: $timestampMode) {
                            Text("Provider default").tag("none")
                            Text("Segments").tag("segment")
                            Text("Words and segments").tag("word")
                        }.labelsHidden()
                    }
                }
            }
            Text("Up to 100 MB. Files above 25 MB use base64 JSON upload; smaller files use multipart.").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var transcriptResult: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                StudioSectionTitle("Transcript")
                Button("Copy") { AppToasts.copy(transcript, what: "Transcript") }.font(.caption)
            }
            Text(transcript)
                .font(ORBFont.body).lineSpacing(4)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orbSurface(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            if let response = lastTranscription {
                if let language = response.language { Text("Language: \(language)").font(.caption) }
                if let duration = response.duration { Text("Duration: \(duration, specifier: "%.2f")s").font(.caption) }
                if let cost = response.usage?.cost { Text("Cost: $\(cost, specifier: "%.5f")").font(.caption) }
                if let segments = response.segments, !segments.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("TIMESTAMPED SEGMENTS").font(.caption.bold())
                        ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                            Text("\(segment.start, specifier: "%.2f")–\(segment.end, specifier: "%.2f")s  \(segment.text)")
                                .font(.caption).textSelection(.enabled)
                        }
                    }
                }
                if let words = response.words, !words.isEmpty {
                    DisclosureGroup("\(words.count) timestamped words") {
                        ForEach(Array(words.enumerated()), id: \.offset) { _, word in
                            Text("\(word.start, specifier: "%.2f")–\(word.end, specifier: "%.2f")s  \(word.word)")
                                .font(.caption).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private var canTranscribe: Bool {
        selectedAudioURL != nil && mode == .stt && !transcriptionModels.isLoading && stage == nil && pendingTranscript == nil
            && transcriptionIntent.permits(transcriptionId, ids: transcriptionModels.models.map(\.id))
            && !service.isWorking && !isSaving && KeychainManager.hasAPIKey
    }

    private func chooseAudio() {
        let panel = NSOpenPanel()
        panel.title = "Choose Audio"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio, .mp3, UTType(filenameExtension: "wav") ?? .audio]
        if panel.runModal() == .OK { selectedAudioURL = panel.url }
    }

    private func transcribe() {
        guard canTranscribe, let url = selectedAudioURL else { return }
        errorMessage = nil
        let requestedModel = transcriptionId
        let language = self.language
        let transcriptionFormat = self.transcriptionFormat
        let timestampMode = self.timestampMode
        stage = "Reading audio…"
        Task {
            defer { stage = nil }
            do {
                try LocalFilePreflight.check(url, limit: LocalFilePreflight.maxTranscriptionBytes, purpose: "transcription")
                // Read off the main actor (STUDIO-10).
                let data = try await LocalFileRead.data(at: url)
                let mime =
                    (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType?.preferredMIMEType)
                    ?? "audio/wav"
                guard transcriptionModels.models.contains(where: { $0.id == requestedModel }) else {
                    errorMessage = "This transcription model is no longer available."
                    return
                }
                stage = "Transcribing audio…"
                var request = TranscriptionRequest(
                    model: requestedModel, filename: url.lastPathComponent,
                    mimeType: mime, audioData: data
                )
                let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
                request.language = trimmedLanguage.isEmpty ? nil : trimmedLanguage
                request.responseFormat = transcriptionFormat
                request.timestampGranularities =
                    transcriptionFormat == "verbose_json" && timestampMode != "none"
                    ? (timestampMode == "word" ? ["word", "segment"] : ["segment"]) : nil
                let response = try await service.transcribe(request)
                transcript = response.text
                lastTranscription = response
                // The picker may have changed while the request was in flight;
                // save the shape that was actually asked for.
                let structured = request.wantsStructuredTranscript
                var details: [String: Any] = ["text": response.text]
                if let language = response.language { details["language"] = language }
                if let duration = response.duration { details["duration"] = duration }
                if let confidence = response.confidence { details["confidence"] = confidence }
                if let task = response.task { details["task"] = task }
                if let usage = response.usage {
                    var usageDetails: [String: Any] = [:]
                    if let cost = usage.cost { usageDetails["cost"] = cost }
                    if let tokens = usage.inputTokens { usageDetails["input_tokens"] = tokens }
                    if let tokens = usage.outputTokens { usageDetails["output_tokens"] = tokens }
                    if let tokens = usage.totalTokens { usageDetails["total_tokens"] = tokens }
                    if let seconds = usage.seconds { usageDetails["seconds"] = seconds }
                    details["usage"] = usageDetails
                }
                if let segments = response.segments {
                    details["segments"] = segments.map { segment -> [String: Any] in
                        var value: [String: Any] = [
                            "id": segment.id, "start": segment.start,
                            "end": segment.end, "text": segment.text,
                        ]
                        if let speaker = segment.speaker { value["speaker"] = speaker }
                        if let tokens = segment.tokens { value["tokens"] = tokens }
                        return value
                    }
                }
                if let words = response.words {
                    details["words"] = words.map { word -> [String: Any] in
                        var value: [String: Any] = ["start": word.start, "end": word.end, "word": word.word]
                        if let confidence = word.confidence { value["confidence"] = confidence }
                        if let speaker = word.speaker { value["speaker"] = speaker }
                        return value
                    }
                }
                let payload =
                    structured ? try JSONSerialization.data(withJSONObject: details, options: [.prettyPrinted, .sortedKeys]) : Data(response.text.utf8)
                let pending = (
                    data: payload, mime: structured ? "application/json" : "text/plain",
                    model: request.model, filename: url.lastPathComponent
                )
                pendingTranscript = pending
                await saveTranscript(pending)
                StudioNotifier.shared.finished(section: SidebarSection.speech.rawValue, title: "Transcription ready", body: "Your transcript is done.")
            } catch is CancellationError {
                // Leave prior transcript alone on cancellation.
            } catch {
                await MainActor.run { errorMessage = error.localizedDescription }
            }
        }
    }

    private func saveTranscript(_ pending: (data: Data, mime: String, model: String, filename: String)) async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            _ = try await creations.save(
                pending.data, mimeType: pending.mime, kind: .transcript,
                modelID: pending.model, prompt: pending.filename)
            pendingTranscript = nil
            errorMessage = nil
        } catch { errorMessage = "Transcript returned, but local save failed: \(error.localizedDescription)" }
    }

    private func savePendingAudio() async {
        guard let pendingAudio, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            lastAudio = try await creations.save(
                pendingAudio.data, mimeType: pendingAudio.mimeType,
                kind: .audio, modelID: pendingAudio.modelID, prompt: pendingAudio.prompt)
            self.pendingAudio = nil
            errorMessage = nil
        } catch {
            errorMessage = "Audio was generated but could not be saved: \(error.localizedDescription)"
        }
    }

    private func exportPendingAudio(_ data: Data, mimeType: String) {
        let panel = NSSavePanel()
        panel.title = "Export Generated Audio"
        let extensionName = creationExtension(
            SavedCreation(
                id: UUID(), kind: .audio, modelID: "",
                prompt: nil, mimeType: mimeType, createdAt: Date(), assetPath: "", checksum: ""))
        panel.nameFieldStringValue = "orb-speech.\(extensionName)"
        if panel.runModal() == .OK, let url = panel.url {
            do { try creations.export(data: data, to: url) } catch { errorMessage = "Audio export failed: \(error.localizedDescription)" }
        }
    }

    private func export(_ creation: SavedCreation) {
        Task {
            do {
                try exportCreation(creation, store: creations)
            } catch { errorMessage = error.localizedDescription }
        }
    }
}

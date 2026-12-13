import Foundation
import ORBCore
import Observation

/// One explicit selection from the browser, never a generation request. The
/// destination checks its own current catalog before applying the selected ID.
@MainActor
@Observable
final class StudioHandoff {
    static let shared = StudioHandoff()

    enum Target: String, CaseIterable, Identifiable {
        case images = "image"
        case video, speech, transcription, embeddings, rerank

        var id: String { rawValue }
        var section: SidebarSection {
            switch self {
            case .images: .images
            case .video: .video
            case .speech, .transcription: .speech
            case .embeddings, .rerank: .embeddings
            }
        }
        var label: String {
            switch self {
            case .images: "Create Image"
            case .video: "Create Video"
            case .speech: "Create Speech"
            case .transcription: "Transcribe Audio"
            case .embeddings: "Create Embeddings"
            case .rerank: "Rerank Documents"
            }
        }
        var icon: String {
            switch self {
            case .transcription: "waveform"
            case .rerank: "list.number"
            default: section.icon
            }
        }
        var endpoint: String {
            switch self {
            case .images: "/images"
            case .video: "/videos"
            case .speech: "/audio/speech"
            case .transcription: "/audio/transcriptions"
            case .embeddings: "/embeddings"
            case .rerank: "/rerank"
            }
        }
    }

    struct Request: Identifiable {
        let id = UUID()
        let target: Target
        let modelID: String
    }

    private(set) var pending: Request?

    /// Route names are authoritative: chat multimodality alone does not
    /// enable a dedicated generation endpoint. Older caches lack routes.
    nonisolated static func targets(for model: ModelInfo) -> [Target] {
        guard !model.isBatchOnly, !model.hasExpired, !model.id.isEmpty else { return [] }
        return Target.allCases.filter { target in
            if let routes = model.apiRoutes {
                return routes.contains { $0.hasSuffix(target.endpoint) }
            }
            return model.outputModalities.contains(target.rawValue)
        }
    }

    static func open(_ target: Target, modelID: String) {
        shared.stage(target, modelID: modelID)
    }

    func stage(_ target: Target, modelID: String) {
        pending = Request(target: target, modelID: modelID)
    }

    func route(using shell: ShellController) {
        guard let pending else { return }
        shell.send(.section(pending.target.section))
    }

    func discardUnlessEntering(_ section: SidebarSection?) {
        if let pending, pending.target.section != section { self.pending = nil }
    }

    func take(for target: Target) -> String? {
        guard let pending, pending.target == target else { return nil }
        self.pending = nil
        return pending.modelID
    }
}

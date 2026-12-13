import Foundation
import Testing

@testable import ORB
@testable import ORBCore

@MainActor
@Suite("Model browser to studio")
struct StudioHandoffTests {
    private func model(outputs: [String], routes: [String]? = nil, expired: Bool = false) throws -> ModelInfo {
        var raw: [String: Any] = [
            "id": "example/model", "name": "Example", "architecture": ["output_modalities": outputs],
        ]
        if let routes { raw["endpoints"] = routes.map { "/api/v1/" + $0 } }
        if expired { raw["expiration_date"] = "2001-01-01" }
        return try JSONDecoder().decode(ModelInfo.self, from: JSONSerialization.data(withJSONObject: raw))
    }

    @Test("Only offer routes the model can actually use")
    func eligibility() throws {
        for (output, route, expected) in [
            ("image", "images", StudioHandoff.Target.images), ("video", "videos", .video),
            ("speech", "audio/speech", .speech), ("transcription", "audio/transcriptions", .transcription),
            ("embeddings", "embeddings", .embeddings), ("rerank", "rerank", .rerank),
        ] {
            let supported = try model(outputs: [output], routes: [route])
            let cached = try model(outputs: [output])
            let batch = try model(outputs: [output], routes: ["batches"])
            let expired = try model(outputs: [output], routes: [route], expired: true)
            #expect(StudioHandoff.targets(for: supported) == [expected])
            #expect(StudioHandoff.targets(for: cached) == [expected])
            #expect(StudioHandoff.targets(for: batch).isEmpty)
            #expect(StudioHandoff.targets(for: expired).isEmpty)
        }
        let chatOnly = try model(outputs: ["text", "image", "audio"], routes: ["chat/completions"])
        #expect(StudioHandoff.targets(for: chatOnly).isEmpty)
        let mixed = try model(outputs: ["image", "text"], routes: ["chat/completions", "images"])
        #expect(StudioHandoff.targets(for: mixed) == [.images])
    }

    @Test("Leaving the destination or locking drops an unconsumed selection")
    func cancelledRoute() {
        let inbox = StudioHandoff()
        inbox.stage(.images, modelID: "example/old")
        inbox.discardUnlessEntering(.images)
        #expect(inbox.pending != nil)
        inbox.discardUnlessEntering(.allModels)
        #expect(inbox.pending == nil)
        inbox.stage(.video, modelID: "example/old")
        inbox.discardUnlessEntering(nil)
        #expect(inbox.pending == nil)
    }

    @Test("Navigate to the right workspace and consume an exact model once")
    func consume() {
        let inbox = StudioHandoff()
        let shell = ShellController()
        inbox.stage(.transcription, modelID: "example/one")
        inbox.route(using: shell)
        #expect(shell.pending?.action == .section(.speech))
        #expect(inbox.take(for: .speech) == nil)
        #expect(inbox.take(for: .transcription) == "example/one")
        #expect(inbox.take(for: .transcription) == nil)
        inbox.stage(.video, modelID: "example/old")
        inbox.stage(.rerank, modelID: "example/new")
        inbox.route(using: shell)
        #expect(shell.pending?.action == .section(.embeddings))
        #expect(inbox.take(for: .video) == nil)
        #expect(inbox.take(for: .rerank) == "example/new")
    }
}

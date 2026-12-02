import Foundation
import Testing
@testable import ORB
@testable import ORBCore

/// Track L (Wave 6): the creation "…" menu used to accept `onError` and never
/// call it, so a failed Copy/Open/Reveal/Share did nothing visible.
@Suite("Creation menu failures reach onError")
@MainActor
struct L6CreationActionErrorTests {
    /// A saved creation whose stored file has since disappeared. Every action
    /// fails while resolving the file, before it touches the pasteboard,
    /// Finder, Quick Look or the share picker.
    private func creationWithMissingFile() async throws -> (root: URL, store: SavedCreationsStore, creation: SavedCreation) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ORB-L6-actions-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let assets = AssetStore(baseDirectory: root.appendingPathComponent("Assets"), database: DatabaseManager())
        let store = try SavedCreationsStore(assetStore: assets, indexURL: root.appendingPathComponent("creations.json"))
        let creation = try await store.save(Data([0, 1, 2, 3]), mimeType: "image/png", kind: .image,
                                            modelID: "vendor/model", prompt: "draw this")
        try FileManager.default.removeItem(at: try store.fileURL(for: creation))
        return (root, store, creation)
    }

    @Test("Reveal, Copy, Share and Open report a missing file through the menu's onError")
    func menuRoutesFailuresToOnError() async throws {
        let fixture = try await creationWithMissingFile()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var messages: [String] = []
        let menu = CreationActionsMenu(creation: fixture.creation, store: fixture.store,
                                       onError: { messages.append($0) })

        for item: CreationActions.Item in [.reveal, .copy, .share, .open] {
            menu.items.run(item)
        }

        #expect(messages.count == 4)
        let prefixes = ["Couldn't show this file in Finder: ", "Couldn't copy this image: ",
                        "Couldn't share this file: ", "Couldn't open this file: "]
        for (message, prefix) in zip(messages, prefixes) {
            #expect(message.hasPrefix(prefix), "\(message)")
            #expect(message.contains("missing"), "\(message)")
        }
    }

    @Test("A preview the file type can't support is an error, not a silent no-op")
    func unpreviewableOpenIsReported() async throws {
        let fixture = try await creationWithMissingFile()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let pcm = SavedCreation(id: UUID(), kind: .audio, modelID: "vendor/tts", prompt: nil,
                                mimeType: "audio/pcm", createdAt: Date(timeIntervalSince1970: 1),
                                assetPath: fixture.creation.assetPath, checksum: fixture.creation.checksum)
        var messages: [String] = []
        CreationActions.perform(.open, pcm, in: fixture.store) { messages.append($0) }
        #expect(messages == ["Couldn't open this file: Quick Look can't preview this file."])
    }
}

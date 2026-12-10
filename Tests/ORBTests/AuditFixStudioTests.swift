import AppKit
import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// A clock the tests move by hand.
@MainActor
private final class StudioFixClock {
    var now = ContinuousClock.now
    func advance(_ duration: Duration) { now = now.advanced(by: duration) }
}

/// Audit E8 and E9: a studio model list is not refetched on every
/// appearance, and it does not wait the generation timeout.
@MainActor
@Suite("Audit fix: studio model lists")
struct AuditFixStudioModelListTests {
    private static let list = #"{"data":[{"id":"a/model","name":"Model"}]}"#
    private let past = CatalogFreshness.lifetime + .seconds(1)

    @Test("the freshness window is exclusive at its end and empty before a load")
    func freshnessWindow() {
        var freshness = CatalogFreshness()
        let start = ContinuousClock.now
        #expect(!freshness.isFresh(at: start))
        freshness.markLoaded(at: start)
        #expect(freshness.isFresh(at: start))
        #expect(freshness.isFresh(at: start.advanced(by: CatalogFreshness.lifetime - .seconds(1))))
        #expect(!freshness.isFresh(at: start.advanced(by: CatalogFreshness.lifetime)))
        freshness.invalidate()
        #expect(!freshness.isFresh(at: start))
    }

    @Test("a failed refresh keeps the list but ends its freshness")
    func failedRefreshIsRetried() async {
        let transport = MockMediaTransport(responses: [.json(Self.list), .status(503, "down"), .json(Self.list)])
        let service = ImageGenService(transport: transport)
        await service.fetchModels()
        await service.fetchModels(force: true)
        #expect(service.models.map(\.id) == ["a/model"])
        #expect(service.modelsError != nil)
        await service.fetchModels()
        #expect(service.modelsError == nil)
        #expect(transport.sentRequests().count == 3)
    }

    @Test("Images: a second appearance reuses the list; Retry and an old list ask again")
    func imageModels() async {
        let transport = MockMediaTransport(responses: [.json(Self.list), .json(Self.list), .json(Self.list)])
        let clock = StudioFixClock()
        let service = ImageGenService(transport: transport)
        service.modelListClock = { clock.now }
        await service.fetchModels()
        #expect(service.models.map(\.id) == ["a/model"])
        await service.fetchModels()
        await service.fetchModels()
        #expect(transport.sentRequests().count == 1)
        await service.fetchModels(force: true)
        #expect(transport.sentRequests().count == 2)
        clock.advance(past)
        await service.fetchModels()
        #expect(transport.sentRequests().count == 3)
    }

    @Test("Video: a second appearance reuses the list; Retry and an old list ask again")
    func videoModels() async {
        let transport = MockMediaTransport(responses: [.json(Self.list), .json(Self.list), .json(Self.list)])
        let clock = StudioFixClock()
        let service = VideoGenService(transport: transport, jobController: JobController(database: DatabaseManager(path: ":memory:")))
        service.modelListClock = { clock.now }
        await service.fetchModels()
        #expect(service.models.map(\.id) == ["a/model"])
        await service.fetchModels()
        #expect(transport.sentRequests().count == 1)
        await service.fetchModels(force: true)
        #expect(transport.sentRequests().count == 2)
        clock.advance(past)
        await service.fetchModels()
        #expect(transport.sentRequests().count == 3)
    }

    @Test("a failed or empty load is never treated as fresh")
    func failureIsNotFresh() async {
        let transport = MockMediaTransport(responses: [.status(503, "down"), .json(#"{"data":[]}"#), .json(Self.list)])
        let service = ImageGenService(transport: transport)
        await service.fetchModels()
        #expect(service.modelsError != nil)
        await service.fetchModels()
        #expect(service.models.isEmpty && service.modelsError == nil)
        await service.fetchModels()
        #expect(service.models.map(\.id) == ["a/model"])
        #expect(transport.sentRequests().count == 3)
    }

    @Test("Speech and Embeddings pickers: one load per modality until it is old; retry asks again")
    func modalityChoices() async {
        let speech = #"{"data":[{"id":"speech/m","name":"Speech","architecture":{"output_modalities":["speech"]}}]}"#
        let transport = MockMediaTransport(responses: [.json(speech), .json(speech), .json(speech), .json(speech)])
        let clock = StudioFixClock()
        let choices = ModalityModelChoices(catalog: GenerateModelCatalog(transport: transport))
        choices.clock = { clock.now }
        await choices.load("speech")
        #expect(choices.models.map(\.id) == ["speech/m"])
        await choices.load("speech")
        #expect(transport.sentRequests().count == 1)
        // Another modality is another list, even inside the window.
        await choices.load("transcription")
        #expect(transport.sentRequests().count == 2)
        await choices.retry()
        #expect(transport.sentRequests().count == 3)
        clock.advance(past)
        await choices.load("transcription")
        #expect(transport.sentRequests().count == 4)
    }

    @Test("a model list uses the short catalog timeout; a paid request keeps the generation timeout")
    func catalogTimeout() throws {
        let transport = MockMediaTransport(responses: [])
        #expect(try transport.publicRequest(path: "images/models").timeoutInterval == MediaTransport.catalogTimeout)
        #expect(MediaTransport.catalogTimeout == 15)
        #expect(try transport.request(path: "images/generations").timeoutInterval == NetworkTimeouts.request)
    }
}

/// Audit F9: a pasted image is converted and written off the main actor.
@MainActor
@Suite("Audit fix: pasted images")
struct AuditFixPastedImageTests {
    private func tiff() throws -> Data {
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(rep.tiffRepresentation)
    }

    @Test("a TIFF paste is read on the main actor and becomes a PNG file off it")
    func tiffPaste() async throws {
        let pasteboard = NSPasteboard(name: .init("orb-auditfix-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let data = try tiff()
        pasteboard.setData(data, forType: .tiff)
        let content = try #require(PasteboardAttachments.content(of: pasteboard))
        #expect(content == .tiff(data))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orb-auditfix-paste-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try await Task.detached {
            #expect(pthread_main_np() == 0)
            return try PasteboardAttachments.files(for: content, directory: directory)
        }.value
        let url = try #require(urls.first)
        #expect(url.pathExtension == "png")
        #expect(try Data(contentsOf: url).prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    }

    @Test("PNG data is written as it is; files pass through; undecodable image data yields nothing")
    func otherContent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orb-auditfix-paste-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let written = try #require(try PasteboardAttachments.files(for: .png(png), directory: directory).first)
        #expect(try Data(contentsOf: written) == png)
        let file = URL(fileURLWithPath: "/tmp/orb-auditfix-example.txt")
        #expect(try PasteboardAttachments.files(for: .files([file]), directory: directory) == [file])
        #expect(try PasteboardAttachments.files(for: .tiff(Data("not an image".utf8)), directory: directory).isEmpty)
        let empty = NSPasteboard(name: .init("orb-auditfix-\(UUID().uuidString)"))
        defer { empty.releaseGlobally() }
        empty.clearContents()
        #expect(PasteboardAttachments.content(of: empty) == nil)
    }
}

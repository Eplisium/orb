import Foundation
import Testing

@testable import ORB
@testable import ORBCore

@MainActor
private final class MediaFixCatalogAssignments {
    private(set) var count = 0
    func attach(to service: APIService) {
        service.addCatalogListener { [weak self] _ in
            self?.count += 1
            return self != nil
        }
    }
}

/// Catalog loader whose answer the test can swap between refreshes.
private final class MediaFixCatalogLoader: @unchecked Sendable {
    private let lock = NSLock()
    private var body: Data
    private var status = 200
    private var calls = 0

    init(body: Data) { self.body = body }

    var requestCount: Int { lock.withLock { calls } }
    func answer(_ data: Data, status code: Int = 200) {
        lock.withLock {
            body = data
            status = code
        }
    }

    func load(_ url: URL) async throws -> (Data, URLResponse) {
        let (data, code) = lock.withLock { () -> (Data, Int) in
            calls += 1
            return (body, status)
        }
        return (data, HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
}

@Suite("MediaFix: catalog refresh skips identical bytes")
@MainActor
struct MediaFixCatalogRefreshTests {
    private func fixture() throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "models_response", withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    /// The fixture catalog with its last model removed: different bytes and
    /// a different model list.
    private func shorterFixture() throws -> Data {
        let object = try #require(JSONSerialization.jsonObject(with: fixture()) as? [String: Any])
        var models = try #require(object["data"] as? [Any])
        models.removeLast()
        return try JSONSerialization.data(withJSONObject: ["data": models])
    }

    private func cacheFile(_ contents: Data?, age: TimeInterval = 3_600) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("orb-mediafix-catalog-\(UUID().uuidString).json")
        if let contents {
            try contents.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        }
        return url
    }

    @Test("a refresh that returns the cached bytes keeps the catalog and still counts as a refresh")
    func identicalBytesDoNotReassign() async throws {
        let bytes = try fixture()
        let cacheURL = try cacheFile(bytes)
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let loader = MediaFixCatalogLoader(body: bytes)
        let service = APIService(cacheURL: cacheURL) { try await loader.load($0) }
        let assignments = MediaFixCatalogAssignments()
        assignments.attach(to: service)
        let started = Date()

        await service.fetchModels()

        #expect(loader.requestCount == 1)
        #expect(assignments.count == 1) // the cache load only
        #expect(service.catalog.count == 3)
        #expect(service.errorMessage == nil)
        #expect(service.lastRefreshError == nil)
        // The refresh succeeded: it is dated now, not an hour ago like the file.
        let refreshed = try #require(service.lastRefresh)
        #expect(refreshed >= started.addingTimeInterval(-1))
        #expect(try Data(contentsOf: cacheURL) == bytes)

        // Same bytes again, now compared with the catalog already on screen.
        await service.fetchModels()
        #expect(loader.requestCount == 2)
        #expect(assignments.count == 1)
        #expect(service.catalog.count == 3)
    }

    @Test("a refresh that returns different bytes replaces the catalog and the cache")
    func changedBytesReassign() async throws {
        let cached = try fixture()
        let fresh = try shorterFixture()
        let cacheURL = try cacheFile(cached)
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let loader = MediaFixCatalogLoader(body: fresh)
        let service = APIService(cacheURL: cacheURL) { try await loader.load($0) }
        let assignments = MediaFixCatalogAssignments()
        assignments.attach(to: service)

        await service.fetchModels()

        #expect(assignments.count == 2) // cache, then network
        #expect(service.catalog.count == 2)
        #expect(try Data(contentsOf: cacheURL) == fresh)

        // The network bytes are now the reference: repeating them is a no-op,
        // and going back to the old bytes is a change again.
        await service.fetchModels()
        #expect(assignments.count == 2)
        loader.answer(cached)
        await service.fetchModels()
        #expect(assignments.count == 3)
        #expect(service.catalog.count == 3)
    }

    @Test("a catalog assigned directly is always replaced by the next refresh")
    func directAssignmentIsNotMistakenForTheResponse() async throws {
        let bytes = try fixture()
        let cacheURL = try cacheFile(nil)
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let loader = MediaFixCatalogLoader(body: bytes)
        let service = APIService(cacheURL: cacheURL) { try await loader.load($0) }
        await service.fetchModels()
        #expect(service.catalog.count == 3)

        service.catalog = Array(service.catalog.prefix(1))
        let assignments = MediaFixCatalogAssignments()
        assignments.attach(to: service)
        await service.fetchModels()

        #expect(assignments.count == 1)
        #expect(service.catalog.count == 3)
    }

    @Test("an HTTP failure keeps showing the cache however old it is")
    func httpFailureUsesStaleCache() async throws {
        let bytes = try fixture()
        let cacheURL = try cacheFile(bytes, age: 90 * 86_400)
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let loader = MediaFixCatalogLoader(body: Data("{}".utf8))
        loader.answer(Data("unavailable".utf8), status: 503)
        let service = APIService(cacheURL: cacheURL) { try await loader.load($0) }

        await service.fetchModels()

        #expect(service.catalog.count == 3)
        #expect(service.errorMessage == nil)
        #expect(service.lastRefreshError != nil)
        let shown = try #require(service.lastRefresh)
        #expect(shown < Date(timeIntervalSinceNow: -89 * 86_400))
        #expect(try Data(contentsOf: cacheURL) == bytes)
        #expect(!service.isLoading)
    }

    @Test("the catalog decode helper orders by name and reports unchanged bytes as nil")
    func decodeHelper() async throws {
        let bytes = try fixture()
        let decoded = try #require(try await APIService.decodeCatalog(bytes))
        #expect(decoded.models.map(\.id) == APIService.catalogOrder(decoded.models).map(\.id))
        #expect(decoded.models.count == 3)
        #expect(try await APIService.decodeCatalog(bytes, unlessDigest: decoded.digest) == nil)
        #expect(try await APIService.decodeCatalog(try shorterFixture(), unlessDigest: decoded.digest)?.models.count == 2)
    }
}

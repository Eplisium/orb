import Foundation
import Observation

// MARK: - Shared Generate model catalog

/// The general models route defaults to text unless output_modalities is sent.
/// Optional capability fields distinguish unknown catalog support from false.
package struct GenerateCatalogModel: Decodable, Sendable, Identifiable {
    package let id: String
    package let name: String
    package let supportedVoices: [String]?
    let architecture: Architecture?
    struct Architecture: Decodable, Sendable {
        let inputModalities: [String]?
        let outputModalities: [String]?
        enum CodingKeys: String, CodingKey {
            case inputModalities = "input_modalities"
            case outputModalities = "output_modalities"
        }
    }
    /// Catalog prices (USD per unit as decimal strings). Optional and
    /// lenient: a missing or odd pricing block never drops the model.
    package var pricing: Pricing? = nil
    package struct Pricing: Decodable, Sendable, Equatable {
        package let prompt: String?
        package let completion: String?
        init(prompt: String?, completion: String? = nil) { self.prompt = prompt; self.completion = completion }
        package init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func value(_ key: CodingKeys) -> String? {
                if let text = try? c.decodeIfPresent(String.self, forKey: key) { return text }
                if let number = try? c.decodeIfPresent(Double.self, forKey: key) { return String(number) }
                return nil
            }
            prompt = value(.prompt)
            completion = value(.completion)
        }
        enum CodingKeys: String, CodingKey { case prompt, completion }
    }
    var outputModalities: [String]? { architecture?.outputModalities }
    enum CodingKeys: String, CodingKey {
        case id, name, architecture, pricing
        case supportedVoices = "supported_voices"
    }
    init(id: String, name: String, supportedVoices: [String]?, architecture: Architecture?, pricing: Pricing? = nil) {
        self.id = id; self.name = name; self.supportedVoices = supportedVoices
        self.architecture = architecture; self.pricing = pricing
    }
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        supportedVoices = try c.decodeIfPresent([String].self, forKey: .supportedVoices)
        architecture = try c.decodeIfPresent(Architecture.self, forKey: .architecture)
        pricing = try? c.decodeIfPresent(Pricing.self, forKey: .pricing)
    }
}

@MainActor
package final class GenerateModelCatalog {
    private let transport: MediaTransport
    package init(transport: MediaTransport = MediaTransport()) { self.transport = transport }

    /// Fetch speech/transcription/rerank through /models, embeddings through
    /// /embeddings/models; omit pagination to receive the full catalog.
    package func fetch(outputModalities: [String]) async throws -> [GenerateCatalogModel] {
        guard !outputModalities.isEmpty,
              outputModalities.allSatisfy({ ["speech", "transcription", "rerank", "embeddings"].contains($0) }) else {
            throw MediaServiceError.invalidPath("output_modalities")
        }
        struct List: Decodable { let data: [GenerateCatalogModel] }
        let embeddingsOnly = outputModalities == ["embeddings"]
        // Public catalog routes: discovery works before a key exists (V-4).
        let request = try transport.publicRequest(
            path: embeddingsOnly ? "embeddings/models" : "models",
            queryItems: embeddingsOnly ? [] : [URLQueryItem(name: "output_modalities", value: outputModalities.joined(separator: ","))]
        )
        return try await transport.send(request, as: List.self).data
    }
}

// MARK: - Embeddings (`POST /embeddings`) + rerank (`POST /rerank`)

package struct EmbeddingRequest: Encodable {
    var model: String
    var input: [String]
    package var dimensions: Int? = nil
    package var inputType: String? = nil
    package var encodingFormat: String? = nil

    package init(
        model: String,
        input: [String],
        dimensions: Int? = nil,
        inputType: String? = nil,
        encodingFormat: String? = nil
    ) {
        self.model = model
        self.input = input
        self.dimensions = dimensions
        self.inputType = inputType
        self.encodingFormat = encodingFormat
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: EmbedKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(input, forKey: .input)
        try container.encodeIfPresent(dimensions, forKey: .dimensions)
        try container.encodeIfPresent(inputType, forKey: .inputType)
        try container.encodeIfPresent(encodingFormat, forKey: .encodingFormat)
    }

    private enum EmbedKeys: String, CodingKey {
        case model, input, dimensions
        case inputType = "input_type"
        case encodingFormat = "encoding_format"
    }
}

package struct EmbeddingResponse: Decodable {
    package struct Item: Decodable {
        package let index: Int?
        package let embedding: [Double]
    }
    package let data: [Item]
    package let usage: ImageGenUsage?
    let id: String?
    let model: String?
    let object: String?
}

package struct RerankRequest: Encodable {
    var model: String
    var query: String
    var documents: [String]
    var topN: Int? = nil

    package init(model: String, query: String, documents: [String], topN: Int? = nil) {
        self.model = model
        self.query = query
        self.documents = documents
        self.topN = topN
    }

    enum CodingKeys: String, CodingKey {
        case model, query, documents
        case topN = "top_n"
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(query, forKey: .query)
        try container.encode(documents, forKey: .documents)
        try container.encodeIfPresent(topN, forKey: .topN)
    }
}

package struct RerankResponse: Decodable {
    package struct Document: Decodable { package let text: String?; package let image: String? }
    package struct Usage: Decodable {
        package let searchUnits: Int?
        package let totalTokens: Int?
        package let cost: Double?
        enum CodingKeys: String, CodingKey {
            case cost
            case searchUnits = "search_units"
            case totalTokens = "total_tokens"
        }
    }
    package struct Item: Decodable {
        package let index: Int
        package let relevanceScore: Double?
        package let document: Document?

        enum CodingKeys: String, CodingKey {
            case index, document
            case relevanceScore = "relevance_score"
        }
    }
    package let results: [Item]
    let id: String?
    let model: String?
    package let provider: String?
    package let usage: Usage?
}

@MainActor
@Observable
package final class EmbeddingService {
    /// Separate in-flight counts (STUDIO-3): an embed finishing must not
    /// re-enable or relabel a rerank that is still running, and vice versa.
    private(set) var embedsInFlight = 0
    private(set) var reranksInFlight = 0
    var lastError: String?
    package var isEmbedding: Bool { embedsInFlight > 0 }
    package var isReranking: Bool { reranksInFlight > 0 }
    /// Either operation running (sidebar busy dot).
    package var isWorking: Bool { isEmbedding || isReranking }

    private let transport: MediaTransport

    package init(transport: MediaTransport = MediaTransport()) { self.transport = transport }

    package func embed(_ request: EmbeddingRequest) async throws -> EmbeddingResponse {
        guard request.dimensions.map({ $0 > 0 }) ?? true,
              request.encodingFormat == nil || request.encodingFormat == "float" else {
            throw MediaServiceError.invalidUpload("Embeddings require positive dimensions and float encoding for vector decoding.")
        }
        embedsInFlight += 1
        defer { embedsInFlight -= 1 }
        let body = try JSONEncoder().encode(request)
        let urlRequest = try transport.request(path: "embeddings", method: "POST", body: body)
        let response: EmbeddingResponse = try await transport.send(urlRequest)
        UsageLedger.shared.record(.embeddings, model: request.model, cost: response.usage?.cost,
                                  promptTokens: response.usage?.promptTokens,
                                  totalTokens: response.usage?.totalTokens)
        return response
    }

    package func rerank(_ request: RerankRequest) async throws -> RerankResponse {
        guard !request.documents.isEmpty, request.topN.map({ $0 > 0 }) ?? true else {
            throw MediaServiceError.invalidUpload("Rerank needs documents and a positive top_n.")
        }
        reranksInFlight += 1
        defer { reranksInFlight -= 1 }
        let body = try JSONEncoder().encode(request)
        let urlRequest = try transport.request(path: "rerank", method: "POST", body: body)
        let response: RerankResponse = try await transport.send(urlRequest)
        UsageLedger.shared.record(.rerank, model: request.model, cost: response.usage?.cost,
                                  totalTokens: response.usage?.totalTokens)
        return response
    }
}

// MARK: - Files (`/files`)

/// One file in the workspace file list.
package struct WorkspaceFile: Codable, Sendable, Identifiable, Hashable {
    package let id: String
    package let filename: String?
    package let mimeType: String?
    package let sizeBytes: Int?
    let createdAt: String?
    let downloadable: Bool?

    enum CodingKeys: String, CodingKey {
        case id, filename
        case mimeType = "mime_type"
        case sizeBytes = "size_bytes"
        case createdAt = "created_at"
        case downloadable
    }
}

struct WorkspaceFileList: Decodable {
    let data: [WorkspaceFile]
    let cursor: String?
    let hasMore: Bool?
    let firstID: String?
    let lastID: String?
    enum CodingKeys: String, CodingKey {
        case data, cursor
        case hasMore = "has_more"
        case firstID = "first_id"
        case lastID = "last_id"
    }
}

/// Confirmation returned by `DELETE /api/v1/files/{file_id}`. The live
/// OpenAPI schema (`FileDeleteResponse`) is a oneOf discriminated by
/// `_shape`: OpenRouter/Anthropic return `{_shape, id, type:
/// "file_deleted"}`, OpenAI returns `{_shape, id, object: "file", deleted:
/// true}`. All documented fields are decoded tolerantly; `fileDeleted`
/// normalizes the three shapes.
struct FileDeleteConfirmation: Decodable, Equatable, Sendable {
    let id: String
    let shape: String?
    let type: String?
    let object: String?
    let deleted: Bool?

    enum CodingKeys: String, CodingKey {
        case id, type, object, deleted
        case shape = "_shape"
    }

    var fileDeleted: Bool {
        deleted ?? (type == "file_deleted")
    }
}

@MainActor
@Observable
package final class FileService {
    /// Documented Files API upload maximum: 100 MiB (104,857,600 bytes).
    /// A larger file is rejected with HTTP 413, so ORB refuses it locally
    /// before any request is sent.
    package static let maxUploadBytes = 104_857_600

    var files: [WorkspaceFile] = []
    package var isLoading = false
    package var lastError: String?

    private let transport: MediaTransport

    package init(transport: MediaTransport = MediaTransport()) { self.transport = transport }

    /// Return a page with its opaque cursor instead of silently dropping pagination.
    func listPage(cursor: String? = nil, limit: Int? = nil) async throws -> WorkspaceFileList {
        guard limit.map({ (1...1000).contains($0) }) ?? true else {
            throw MediaServiceError.invalidUpload("File page limit must be 1 through 1000.")
        }
        var query: [URLQueryItem] = []
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await transport.send(transport.request(path: "files", queryItems: query))
    }

    /// `GET /files/{file_id}` returns a direct FileResponse (no data envelope).
    func getMetadata(id: String) async throws -> WorkspaceFile {
        guard !id.isEmpty, !id.contains("/"), !id.contains("?"), !id.contains("#") else {
            throw MediaServiceError.invalidPath(id)
        }
        return try await transport.send(transport.request(path: "files/\(id)"))
    }

    func fetchFiles() async {
        guard !isLoading else { return }
        isLoading = true
        lastError = nil
        defer { isLoading = false }
        do {
            let list = try await listPage()
            files = list.data
        } catch is CancellationError {
            // Leave prior files in place; a cancelled refresh is not an error.
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Uploads raw bytes as multipart/form-data. Returns the stored file.
    /// Uploads are validated client-side before any request: the Files API
    /// rejects empty files with 400 and files over 100 MiB with 413, so ORB
    /// refuses both locally with a clear message.
    func upload(filename: String, mimeType: String, data: Data) async throws -> WorkspaceFile {
        guard !data.isEmpty else {
            throw MediaServiceError.invalidUpload(
                "\"\(filename)\" is empty; the Files API rejects empty files."
            )
        }
        guard data.count <= Self.maxUploadBytes else {
            throw MediaServiceError.invalidUpload(
                "\"\(filename)\" is \(data.count) bytes and exceeds the 100 MiB upload limit (104,857,600 bytes)."
            )
        }
        let boundary = "ORB-\(UUID().uuidString)"
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"\(Self.safeMultipartFilename(filename))\"\r\n")
        append("Content-Type: \(mimeType)\r\n\r\n")
        body.append(data)
        append("\r\n--\(boundary)--\r\n")

        var request = try transport.request(path: "files", method: "POST")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try await transport.send(request)
    }

    /// A filename safe to quote inside a multipart `Content-Disposition`
    /// header: quotes, backslashes and line breaks would end the quoted
    /// string or the header itself. Shared by every multipart upload.
    nonisolated static func safeMultipartFilename(_ name: String) -> String {
        name.replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
    }

    /// Deletes a workspace file (`DELETE /api/v1/files/{file_id}`).
    /// Deletion is irreversible, so the service refuses to act without an
    /// explicit `confirming: true` — the view layer must only pass it after
    /// the user confirmed the exact target. The local list is updated only
    /// after the confirmed request succeeds.
    @discardableResult
    func delete(id: String, confirming: Bool) async throws -> FileDeleteConfirmation {
        guard confirming else {
            throw MediaServiceError.deleteNotConfirmed(id)
        }
        let request = try transport.request(path: "files/\(id)", method: "DELETE")
        let confirmation: FileDeleteConfirmation = try await transport.send(request)
        guard confirmation.id == id, confirmation.fileDeleted else {
            throw MediaServiceError.decoding("The server did not confirm deletion of the requested file. Refresh the file list before trying again.")
        }
        files.removeAll { $0.id == id }
        return confirmation
    }

    /// Downloads raw bytes for server-side files (uploads return 400).
    func downloadContent(id: String) async throws -> (Data, String?) {
        let request = try transport.request(path: "files/\(id)/content")
        return try await transport.sendRaw(request)
    }
}

// MARK: - Generation metadata (`GET /generation`)

/// Per-request metadata for a completed generation (`gen-…` id).
struct GenerationMetadata: Decodable {
    struct Payload: Decodable {
        let id: String?
        let model: String?
        let providerName: String?
        let finishReason: String?
        let totalCost: Double?
        let tokensPrompt: Int?
        let tokensCompletion: Int?
        let latency: Int?
        let streamed: Bool?

        enum CodingKeys: String, CodingKey {
            case id, model, latency, streamed
            case providerName = "provider_name"
            case finishReason = "finish_reason"
            case totalCost = "total_cost"
            case tokensPrompt = "tokens_prompt"
            case tokensCompletion = "tokens_completion"
        }
    }
    let data: Payload
}

@MainActor
@Observable
final class GenerationService {
    private let transport: MediaTransport

    init(transport: MediaTransport = MediaTransport()) { self.transport = transport }

    func fetch(id: String) async throws -> GenerationMetadata.Payload {
        let request = try transport.request(
            path: "generation",
            queryItems: [URLQueryItem(name: "id", value: id)]
        )
        let response: GenerationMetadata = try await transport.send(request)
        return response.data
    }
}

// MARK: - Providers, key info, usage accounting

/// One row of `GET /providers`.
package struct ProviderInfo: Codable, Sendable, Identifiable, Hashable {
    package let name: String
    package let slug: String

    package var id: String { slug }

    enum CodingKeys: String, CodingKey { case name, slug }
}

struct ProviderList: Decodable {
    let data: [ProviderInfo]
}

/// `GET /key` — info about the current API key (limits, usage).
package struct KeyInfo: Decodable {
    package let label: String?
    package let usage: Double?
    package let limit: Double?
    package let limitRemaining: Double?
    package let limitReset: String?
    package let usageDaily: Double?
    package let usageWeekly: Double?
    package let usageMonthly: Double?
    package let isFreeTier: Bool?
    package let isProvisioningKey: Bool?
    package let isManagementKey: Bool?
    package let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case label, usage, limit
        case limitRemaining = "limit_remaining"
        case limitReset = "limit_reset"
        case usageDaily = "usage_daily"
        case usageWeekly = "usage_weekly"
        case usageMonthly = "usage_monthly"
        case isFreeTier = "is_free_tier"
        case isProvisioningKey = "is_provisioning_key"
        case isManagementKey = "is_management_key"
        case expiresAt = "expires_at"
    }
}

@MainActor
@Observable
package final class DirectoryService {
    package var providers: [ProviderInfo] = []
    package var keyInfo: KeyInfo?
    package var lastError: String?
    /// The message `fetchKeyInfo` last put in `lastError`, so a later
    /// successful key lookup clears its own error and not a providers one.
    private var keyInfoError: String?

    private let transport: MediaTransport

    package init(transport: MediaTransport = MediaTransport()) { self.transport = transport }

    package func fetchProviders() async {
        do {
            // Public endpoint: never read the Keychain just to list providers.
            let list: ProviderList = try await transport.send(transport.publicRequest(path: "providers"))
            providers = list.data
        } catch is CancellationError {
            // Leave prior providers in place; a cancelled refresh is not an error.
        } catch {
            lastError = error.localizedDescription
        }
    }

    package func fetchKeyInfo() async {
        do {
            let request = try transport.request(path: "key")
            struct Envelope: Decodable { let data: KeyInfo }
            keyInfo = try await transport.send(request, as: Envelope.self).data
            if lastError == keyInfoError { lastError = nil }
            keyInfoError = nil
        } catch is CancellationError {
            // Leave prior key info in place; a cancelled refresh is not an error.
        } catch {
            // The details on screen describe whichever key answered last. If
            // the current key cannot be read (replaced, revoked, removed),
            // they must not stay up as though they were still its details.
            keyInfo = nil
            lastError = error.localizedDescription
            keyInfoError = lastError
        }
    }
}

// MARK: - Local file size preflight

/// Checks a local file's size from metadata before any bytes are read, so a
/// huge pick fails fast instead of being loaded into memory first.
package enum LocalFilePreflight {
    /// Largest audio file ORB will send for transcription. Above 25 MB the
    /// request is base64 JSON (~1.33× in memory), so cap it well below the
    /// point where a single request would hold hundreds of MB.
    package static let maxTranscriptionBytes = 100 * 1024 * 1024

    /// Size in bytes from `fileSizeKey` (no read). Throws for directories or
    /// unreadable metadata.
    static func size(of url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey, .isRegularFileKey])
        guard values.isDirectory != true, let size = values.fileSize else {
            throw MediaServiceError.invalidUpload("\"\(url.lastPathComponent)\" is not a regular file.")
        }
        return size
    }

    /// Validates the size against `limit` (and non-empty) without reading.
    @discardableResult
    package static func check(_ url: URL, limit: Int, purpose: String) throws -> Int {
        let bytes = try size(of: url)
        guard bytes > 0 else {
            throw MediaServiceError.invalidUpload("\"\(url.lastPathComponent)\" is empty.")
        }
        guard bytes <= limit else {
            let fmt = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            let max = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)
            throw MediaServiceError.invalidUpload("\"\(url.lastPathComponent)\" is \(fmt), over the \(max) \(purpose) limit.")
        }
        return bytes
    }
}

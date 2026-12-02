import Foundation

// Shared plumbing for the W10 advanced-API adapters (Responses, Messages,
// Batches) and the W11 management inventory: URL policy, credentialed
// request construction, the JSON POST endpoint used by Responses/Messages,
// typed errors and their user-facing text, SSE framing and payload parsing.
// Each adapter keeps only its endpoint-specific contract (request/response
// models, event vocabulary, terminal events, status mapping).

// MARK: - URL policy

enum AdapterURLError: Error, Equatable, LocalizedError {
    case untrustedURL(String)

    var errorDescription: String? {
        switch self {
        case .untrustedURL(let url): return AdapterErrorText.untrustedURL(url)
        }
    }
}

/// URL policy shared by the advanced API adapters.
///
/// Same security spirit as `MediaEndpointURL` — HTTPS, `openrouter.ai` host
/// only, standard port, no user info, no dot-segment escapes — but the path
/// prefix is a parameter. `MediaEndpointURL` hard-codes the `/api/v1/`
/// prefix and its media-specific rules; adapters keep their own exact
/// prefixes (e.g. `/api/v1/batches`) and must not route paths through it.
enum AdapterURL {
    static let allowedHost = "openrouter.ai"

    /// Validates an exact adapter endpoint before any credential may be
    /// attached. `allowCollectionRoot` permits the bare collection path
    /// (e.g. POST to `/api/v1/batches` itself); sub-resource requests set
    /// it false so the path must extend past the prefix.
    static func validate(_ url: URL, pathPrefix: String, allowCollectionRoot: Bool = false) throws -> URL {
        func reject() -> AdapterURLError { .untrustedURL(url.absoluteString) }
        guard url.scheme?.lowercased() == "https" else { throw reject() }
        guard url.host?.lowercased() == allowedHost else { throw reject() }
        guard url.port == nil || url.port == 443 else { throw reject() }
        guard url.user == nil, url.password == nil else { throw reject() }
        let path = url.path
        let validLength =
            allowCollectionRoot
            ? path.count >= pathPrefix.count
            : path.count > pathPrefix.count
        guard validLength, path.hasPrefix(pathPrefix) else { throw reject() }
        let segments = path.split(separator: "/")
        guard !segments.contains(where: { $0 == "." || $0 == ".." }) else { throw reject() }
        return url
    }

    /// Appends one opaque identifier segment (e.g. a batch ID) to a base
    /// URL, percent-encodes it, and re-validates the result before any
    /// caller can attach credentials.
    static func url(_ base: URL, appendingSegment segment: String, pathPrefix: String) throws -> URL {
        guard !segment.isEmpty,
            segment != ".", segment != "..",
            !segment.contains("/"), !segment.contains("?"), !segment.contains("#")
        else { throw AdapterURLError.untrustedURL(segment) }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
        guard let url = URL(string: base.absoluteString + "/" + encoded) else {
            throw AdapterURLError.untrustedURL(segment)
        }
        return try validate(url, pathPrefix: pathPrefix)
    }
}

// MARK: - Credentialed requests

/// Request construction shared by every adapter.
enum AdapterRequest {
    /// A request to an already validated URL carrying the bearer credential
    /// and ORB's attribution header.
    ///
    /// Callers validate the URL BEFORE reading the credential they pass in,
    /// so a bearer token can never be attached to an unapproved origin.
    static func authorized(url: URL, method: String, bearer key: String) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: NetworkTimeouts.request)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        // F12: no HTTP-Referer until an owner-approved URL exists; the
        // documented display-name header stays.
        request.setValue("ORB", forHTTPHeaderField: "X-OpenRouter-Title")
        return request
    }
}

/// One documented JSON POST endpoint with a streaming variant — the shared
/// mechanics of the Responses and Messages adapters. The adapters supply only
/// their body encoder, event decoder and terminal-event rule.
struct AdapterJSONEndpoint: Sendable {
    let url: URL
    let pathPrefix: String
    let transport: MediaTransport
    let streamTransport: any HTTPStreamingTransport

    /// Non-streaming POST. Transport failures surface as `AdapterServiceError`.
    func send<Response: Decodable>(_: Response.Type, body: () throws -> Data) async throws -> Response {
        let urlRequest = try request(accept: "application/json", body: body)
        do {
            return try await transport.send(urlRequest, as: Response.self)
        } catch let error as MediaServiceError {
            throw AdapterServiceError.from(error)
        }
    }

    /// Streaming POST pumped through `AdapterStreamPump`. Cancellation stays a
    /// `CancellationError`; any other pre-head failure is `.transport`.
    func stream<Event: Sendable>(
        body: () throws -> Data,
        map: @escaping @Sendable (Data) throws -> [Event],
        isTerminal: @escaping @Sendable (Event) -> Bool
    ) async throws -> AsyncThrowingStream<Event, Error> {
        let urlRequest = try request(accept: "text/event-stream", body: body)
        let raw: HTTPStreamResponse
        do {
            raw = try await streamTransport.bytes(for: urlRequest)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AdapterStreamError.transport(error.localizedDescription)
        }
        return try await AdapterStreamPump.run(
            response: raw.response,
            body: raw.body,
            map: map,
            isTerminal: isTerminal
        )
    }

    /// The order is contractual: URL policy, then the credential, then the
    /// body — a missing key wins over an unencodable body, and nothing is
    /// sent when either fails.
    private func request(accept: String, body: () throws -> Data) throws -> URLRequest {
        let validated = try AdapterURL.validate(url, pathPrefix: pathPrefix, allowCollectionRoot: true)
        let key: String
        do {
            key = try transport.apiKey()
        } catch let error as MediaServiceError {
            throw AdapterServiceError.from(error)
        } catch {
            throw AdapterServiceError.missingAPIKey
        }
        var urlRequest = AdapterRequest.authorized(url: validated, method: "POST", bearer: key)
        urlRequest.setValue(accept, forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try body()
        return urlRequest
    }
}

// MARK: - Error text

/// User-facing failure text shared by every adapter error surface, so the
/// same failure reads the same whichever adapter raised it.
enum AdapterErrorText {
    static let missingAPIKey = "An OpenRouter API key is required."

    static func untrustedURL(_ url: String) -> String {
        "Refusing to attach credentials to untrusted URL: \(url)"
    }

    static func transport(_ message: String) -> String {
        "Network error while contacting OpenRouter: \(message)"
    }

    static func decoding(_ message: String, of subject: String = "OpenRouter response") -> String {
        "Could not decode the \(subject): \(message)"
    }

    /// `inferenceKeyHints` adds the 401 (check the key) and 402 (credits)
    /// advice that only applies to inference-key requests. The management
    /// surface maps 401/403 to its own case and keeps generic text otherwise.
    static func http(status: Int, message: String, inferenceKeyHints: Bool = true) -> String {
        switch status {
        case 401 where inferenceKeyHints:
            return "OpenRouter rejected the API key. Check it in Settings → Accounts & Keys. \(message)"
        case 402 where inferenceKeyHints:
            return "OpenRouter credits are exhausted. \(message)"
        case 429:
            return "OpenRouter rate limit reached. \(message)"
        case 500...599:
            return "OpenRouter is temporarily unavailable (HTTP \(status)). \(message)"
        default:
            return "OpenRouter HTTP \(status): \(message)"
        }
    }
}

// MARK: - Typed service error

/// Typed failure surface for the Responses and Messages adapters. Every
/// error thrown by those adapters is one of these cases — never a raw
/// `URLError` — so feature code presents one coherent failure shape.
enum AdapterServiceError: Error, Equatable, LocalizedError {
    case missingAPIKey
    case invalidRequest(String)
    case untrustedURL(String)
    case http(status: Int, message: String)
    case transport(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return AdapterErrorText.missingAPIKey
        case .invalidRequest(let message): return "Could not encode the request: \(message)"
        case .untrustedURL(let url): return AdapterErrorText.untrustedURL(url)
        case .http(let status, let message): return AdapterErrorText.http(status: status, message: message)
        case .transport(let message): return AdapterErrorText.transport(message)
        case .decoding(let message): return AdapterErrorText.decoding(message)
        }
    }

    /// The single classification of media-transport failures for every
    /// adapter: request-shape rejections become `.invalidRequest`, the rest
    /// map one-to-one. `BatchAdapter` re-labels the result for its surface.
    static func from(_ error: MediaServiceError) -> AdapterServiceError {
        switch error {
        case .missingAPIKey:
            return .missingAPIKey
        case .invalidPath(let p), .invalidUpload(let p), .deleteNotConfirmed(let p), .resumeUnavailable(let p):
            return .invalidRequest(p)
        case .untrustedURL(let u):
            return .untrustedURL(u)
        case .http(let status, let message):
            return .http(status: status, message: message)
        case .transport(let m):
            return .transport(m)
        case .decoding(let m):
            return .decoding(m)
        }
    }
}

// MARK: - HTTP error envelope

/// Tolerant parser for OpenRouter's documented error envelopes:
/// Responses style `{"error":{"code":"invalid_prompt","message":"…"}}`,
/// Anthropic Messages style `{"type":"error","error":{"type":"invalid_request_error","message":"…"}}`,
/// and the generic `{"error":{"message":"…"}}` shape. Never throws — an
/// unparseable body falls back to the raw prefix so the status is never lost.
struct AdapterHTTPErrorEnvelope: Equatable, Sendable {
    let status: Int
    let code: String?
    let errorType: String?
    let message: String

    static func parse(status: Int, data: Data) -> AdapterHTTPErrorEnvelope {
        let raw = String(decoding: data.prefix(512), as: UTF8.self)
        guard let value = JSONValue.parse(String(decoding: data, as: UTF8.self)),
            let object = value.objectValue
        else {
            return .init(status: status, code: nil, errorType: nil, message: raw.isEmpty ? "Unknown error" : raw)
        }
        let error = object["error"]?.objectValue
        let code = error?["code"]?.stringValue
        let errorType = error?["type"]?.stringValue
        let message = error?["message"]?.stringValue ?? raw
        return .init(
            status: status,
            code: code,
            errorType: errorType,
            message: message.isEmpty ? "Unknown error" : message
        )
    }
}

// MARK: - Streaming support

/// Typed failure surface for adapter streaming. `http` carries the parsed
/// error envelope because the streaming path owns the response body.
enum AdapterStreamError: Error, Equatable, LocalizedError {
    case nonHTTPResponse
    case http(status: Int, code: String?, errorType: String?, message: String)
    case malformedEvent(String)
    case eventTooLarge(limit: Int)
    case incompleteEventAtEOF(String)
    case abruptEOF
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .nonHTTPResponse:
            return "OpenRouter returned a non-HTTP response."
        case .http(let status, _, _, let message):
            return "OpenRouter HTTP \(status): \(message)"
        case .malformedEvent(let raw):
            return "Malformed OpenRouter stream event: \(raw)"
        case .eventTooLarge(let limit):
            return "OpenRouter stream event exceeded \(limit) bytes."
        case .incompleteEventAtEOF(let raw):
            return "OpenRouter stream ended inside an event: \(raw)"
        case .abruptEOF:
            return "OpenRouter stream ended before a terminal event."
        case .transport(let message):
            return AdapterErrorText.transport(message)
        }
    }
}

/// Byte-level SSE framer producing raw `data:` payloads for the
/// Responses/Messages event vocabularies.
///
/// Same framing semantics as `ServerSentEventDecoder` (split-UTF-8 safe,
/// CRLF tolerated, comment/keepalive lines skipped, multi-line data joined),
/// but event-type agnostic: `event:` lines carry no payload the adapters
/// need — the JSON `type` field inside `data:` is authoritative per the
/// documented wire format.
struct AdapterSSEFramer {
    private var pending = Data()
    private var dataLines: [Data] = []
    private var eventBytes = 0
    private let maxEventBytes: Int
    private let diagnosticLimit: Int

    init(maxEventBytes: Int = 1_048_576, diagnosticLimit: Int = 512) {
        self.maxEventBytes = maxEventBytes
        self.diagnosticLimit = diagnosticLimit
    }

    mutating func consume<S: DataProtocol>(_ fragment: S) throws -> [Data] {
        var output: [Data] = []
        // A network chunk may contain many complete events. Bound the active
        // line/event, not the aggregate delivery, and drain before continuing.
        for byte in fragment {
            pending.append(byte)
            guard pending.count <= maxEventBytes - eventBytes + 1 else {
                throw AdapterStreamError.eventTooLarge(limit: maxEventBytes)
            }
            guard byte == 0x0A else { continue }
            var line = Data(pending.dropLast())
            pending.removeAll(keepingCapacity: true)
            if line.last == 0x0D { line.removeLast() }

            if line.isEmpty {
                if !dataLines.isEmpty {
                    output.append(Data(dataLines.joined(separator: Data([0x0A]))))
                    dataLines.removeAll(keepingCapacity: true)
                    eventBytes = 0
                }
                continue
            }
            if line.first == 0x3A { continue } // comment / keepalive

            let prefix = Data("data:".utf8)
            guard line.starts(with: prefix) else { continue } // `event:`/`id:`/`retry:` lines
            var value = Data(line.dropFirst(prefix.count))
            if value.first == 0x20 { value.removeFirst() }
            eventBytes += value.count + (dataLines.isEmpty ? 0 : 1)
            guard eventBytes <= maxEventBytes else {
                throw AdapterStreamError.eventTooLarge(limit: maxEventBytes)
            }
            dataLines.append(value)
        }
        return output
    }

    mutating func finish() throws -> [Data] {
        guard pending.isEmpty, dataLines.isEmpty else {
            let raw = diagnostic(Data(dataLines.joined(separator: Data([0x0A]))) + pending)
            throw AdapterStreamError.incompleteEventAtEOF(raw)
        }
        return []
    }

    private func diagnostic(_ bytes: Data) -> String {
        String(decoding: bytes.prefix(diagnosticLimit), as: UTF8.self)
    }
}

enum AdapterStreamPump {
    /// Validates the response head, then pumps SSE payloads through `map`,
    /// ending the stream at the first terminal event.
    ///
    /// A body that ends without a terminal event fails with `.abruptEOF` —
    /// a silently truncated stream must never look like success.
    static func run<Event: Sendable>(
        response: URLResponse,
        body: AsyncThrowingStream<Data, Error>,
        map: @escaping @Sendable (Data) throws -> [Event],
        isTerminal: @escaping @Sendable (Event) -> Bool
    ) async throws -> AsyncThrowingStream<Event, Error> {
        guard let http = response as? HTTPURLResponse else {
            throw AdapterStreamError.nonHTTPResponse
        }
        if !(200..<300).contains(http.statusCode) {
            var data = Data()
            let maxErrorBodyBytes = 16_384
            do {
                for try await chunk in body {
                    let remaining = max(0, maxErrorBodyBytes - data.count)
                    if remaining > 0 { data.append(chunk.prefix(remaining)) }
                    if data.count >= maxErrorBodyBytes { break }
                }
            } catch { /* the status remains the primary failure */  }
            let parsed = AdapterHTTPErrorEnvelope.parse(status: http.statusCode, data: data)
            throw AdapterStreamError.http(
                status: http.statusCode,
                code: parsed.code,
                errorType: parsed.errorType,
                message: parsed.message
            )
        }

        return AsyncThrowingStream { continuation in
            let producer = Task {
                var framer = AdapterSSEFramer()
                var terminal = false
                func dispatch(_ events: [Event]) -> Bool {
                    for event in events {
                        if isTerminal(event) {
                            terminal = true
                            continuation.yield(event)
                            return true
                        }
                        continuation.yield(event)
                    }
                    return false
                }
                do {
                    var iterator = body.makeAsyncIterator()
                    pump: while true {
                        guard let chunk = try await iterator.next() else { break }
                        for payload in try framer.consume(chunk) {
                            if dispatch(try map(payload)) { break pump }
                        }
                    }
                    // A terminal event ends consumption before upstream EOF.
                    // Residual bytes may be a fragmented trailing sentinel;
                    // only validate EOF framing if no terminal was dispatched.
                    if !terminal {
                        for payload in try framer.finish() {
                            if dispatch(try map(payload)) { break }
                        }
                    }
                    guard terminal else { throw AdapterStreamError.abruptEOF }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
    }
}

// MARK: - Stream payload parsing

/// Parsing steps shared by the Responses and Messages event decoders. Each
/// decoder keeps its own event vocabulary; the envelope rules live here.
enum AdapterStreamPayload {
    /// The documented `data: [DONE]` sentinel.
    static let done = Data("[DONE]".utf8)

    /// One `data:` payload as a JSON object, or `.malformedEvent`.
    static func object(_ payload: Data) throws -> [String: JSONValue] {
        guard let value = JSONValue.parse(String(decoding: payload, as: UTF8.self)),
            let object = value.objectValue
        else {
            throw malformed(payload)
        }
        return object
    }

    /// The authoritative JSON `type` discriminator, or `.malformedEvent`.
    static func type(of object: [String: JSONValue], payload: Data) throws -> String {
        guard let type = object["type"]?.stringValue else { throw malformed(payload) }
        return type
    }

    /// A non-negative integer index field, or nil.
    static func index(_ value: JSONValue?) -> Int? {
        guard let double = value?.doubleValue, double >= 0 else { return nil }
        // Double(Int.max) rounds above Int.max on 64-bit hosts. An exact
        // conversion rejects overflow, fractions and nonfinite values safely.
        return Int(exactly: double)
    }

    private static func malformed(_ payload: Data) -> AdapterStreamError {
        .malformedEvent(String(decoding: payload.prefix(512), as: UTF8.self))
    }
}

// MARK: - JSON helpers

extension JSONValue {
    /// Decodes a typed value out of a dynamically-shaped JSON subtree,
    /// returning nil when the subtree does not match the target type.
    func decode<T: Decodable>(as type: T.Type) -> T? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - Shared usage detail

/// Upstream cost breakdown shared by the live `CostDetails` and Responses
/// `Usage.cost_details` schemas. Every field is optional: providers omit
/// the pieces they do not meter, and a missing figure is unknown, not zero.
struct AdapterCostDetails: Decodable, Equatable, Sendable {
    var upstreamInferenceCost: Double? = nil
    var upstreamInferencePromptCost: Double? = nil
    var upstreamInferenceCompletionsCost: Double? = nil
    var upstreamInferenceInputCost: Double? = nil
    var upstreamInferenceOutputCost: Double? = nil
    var serverToolCost: Double? = nil

    enum CodingKeys: String, CodingKey {
        case upstreamInferenceCost = "upstream_inference_cost"
        case upstreamInferencePromptCost = "upstream_inference_prompt_cost"
        case upstreamInferenceCompletionsCost = "upstream_inference_completions_cost"
        case upstreamInferenceInputCost = "upstream_inference_input_cost"
        case upstreamInferenceOutputCost = "upstream_inference_output_cost"
        case serverToolCost = "server_tool_cost"
    }
}

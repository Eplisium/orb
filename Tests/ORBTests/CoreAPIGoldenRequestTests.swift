import Foundation
import Testing

@testable import ORB
@testable import ORBCore

// Whole-request and error-surface goldens for the Core/API adapters
// (Messages, Responses, Batch) and the management inventory service.
//
// These freeze the wire format captured from the pre-dedupe adapters:
// method, exact URL, the complete header set, timeout, and the complete
// body (canonical JSON for encoder-built bodies, exact bytes for the
// order-sensitive batch envelope). They also pin the precedence of local
// failures (URL policy → credential → body) and every user-visible error
// string, so a shared-plumbing refactor cannot change what is sent or shown.

private enum CoreAPIGolden {
    static let inferenceHeadersJSON = [
        "Accept": "application/json",
        "Content-Type": "application/json",
        "X-OpenRouter-Title": "ORB",
        "Authorization": "Bearer test-key",
    ]
    static let inferenceHeadersSSE = [
        "Accept": "text/event-stream",
        "Content-Type": "application/json",
        "X-OpenRouter-Title": "ORB",
        "Authorization": "Bearer test-key",
    ]

    /// Canonical JSON text: sorted keys, unescaped slashes. Bodies built with
    /// `JSONEncoder` + dictionary-backed `JSONValue` have no stable key order,
    /// so their whole content is compared canonically.
    static func canonical(_ data: Data?) throws -> String {
        let data = try #require(data)
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let out = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        )
        return String(decoding: out, as: UTF8.self)
    }

    /// Canonical form of a golden literal (same normalization as the wire body,
    /// so float formatting and key order cannot cause false mismatches).
    static func canonical(_ text: String) throws -> String {
        try canonical(Data(text.utf8))
    }

    static func sse(_ payload: String) -> Data { Data("data: \(payload)\n\n".utf8) }

    static func transport(key: @escaping @Sendable () throws -> String) -> MediaTransport {
        MediaTransport(session: URLSession(configuration: .ephemeral), apiKeyProvider: key)
    }

    static func drain<Event>(_ stream: AsyncThrowingStream<Event, Error>) async throws -> [Event] {
        var events: [Event] = []
        for try await event in stream { events.append(event) }
        return events
    }
}

/// Streaming transport that fails before any response head.
private struct CoreAPIGoldenFailingStreamTransport: HTTPStreamingTransport {
    let error: any Error & Sendable
    func bytes(for request: URLRequest) async throws -> HTTPStreamResponse { throw error }
}

private struct CoreAPIGoldenOpaqueError: Error, LocalizedError {
    var errorDescription: String? { "opaque keychain failure" }
}

// MARK: - Messages

@Suite("Core/API golden: Messages requests")
struct CoreAPIGoldenMessagesTests {
    static let request = MessagesAPIRequest(
        model: "anthropic/claude-sonnet-4",
        messages: [
            .init(role: .user, content: .text("Hi")),
            .init(
                role: .assistant,
                content: .blocks([
                    .thinking(thinking: "t", signature: "s"),
                    .toolUse(id: "toolu_1", name: "read_file", input: .object(["path": .string("a.txt")])),
                    .text(text: "ok", citations: nil),
                ])),
            .init(
                role: .user,
                content: .blocks([
                    .toolResult(toolUseID: "toolu_1", content: .string("done"), isError: false),
                    .redactedThinking(data: "r"),
                    .unknown(.object(["type": .string("x_ext"), "v": .number(1)])),
                ])),
        ],
        maxTokens: 64,
        system: .blocks([.text(text: "sys", citations: nil)]),
        temperature: 0.5,
        topP: 0.9,
        topK: 40,
        stopSequences: ["END"]
    )

    static let body =
        #"{"max_tokens":64,"messages":[{"content":"Hi","role":"user"},{"content":[{"signature":"s","thinking":"t","type":"thinking"},{"id":"toolu_1","input":{"path":"a.txt"},"name":"read_file","type":"tool_use"},{"text":"ok","type":"text"}],"role":"assistant"},{"content":[{"content":"done","is_error":false,"tool_use_id":"toolu_1","type":"tool_result"},{"data":"r","type":"redacted_thinking"},{"type":"x_ext","v":1}],"role":"user"}],"model":"anthropic/claude-sonnet-4","stop_sequences":["END"],"system":[{"text":"sys","type":"text"}],"temperature":0.5,"top_k":40,"top_p":0.9}"#

    @Test("non-streaming send: whole request golden")
    func sendGolden() async throws {
        let json = MockMediaTransport(responses: [.json(#"{"id":"msg_1","content":[]}"#)])
        let adapter = MessagesAdapter(transport: json, streamTransport: SSEFixtureTransport([]))
        _ = try await adapter.send(Self.request)

        let sent = try #require(json.sentRequests().first)
        #expect(json.sentCount() == 1)
        #expect(sent.httpMethod == "POST")
        #expect(sent.url?.absoluteString == "https://openrouter.ai/api/v1/messages")
        #expect(sent.allHTTPHeaderFields == CoreAPIGolden.inferenceHeadersJSON)
        #expect(sent.timeoutInterval == NetworkTimeouts.request)
        let actual = try CoreAPIGolden.canonical(sent.httpBody)
        #expect(try actual == CoreAPIGolden.canonical(Self.body))
    }

    @Test("streaming: whole request golden adds stream:true and the SSE Accept header")
    func streamGolden() async throws {
        let stream = SSEFixtureTransport([.init(chunks: [CoreAPIGolden.sse(#"{"type":"message_stop"}"#)])])
        let adapter = MessagesAdapter(transport: MockMediaTransport(responses: []), streamTransport: stream)
        let events = try await CoreAPIGolden.drain(try await adapter.stream(Self.request))
        #expect(events == [.messageStop(metadata: nil)])

        let sent = try #require(await stream.requests.first)
        #expect(await stream.requests.count == 1)
        #expect(sent.httpMethod == "POST")
        #expect(sent.url?.absoluteString == "https://openrouter.ai/api/v1/messages")
        #expect(sent.allHTTPHeaderFields == CoreAPIGolden.inferenceHeadersSSE)
        #expect(sent.timeoutInterval == NetworkTimeouts.request)
        let expected = String(Self.body.dropLast()) + #","stream":true}"#
        let actual = try CoreAPIGolden.canonical(sent.httpBody)
        #expect(try actual == CoreAPIGolden.canonical(expected))
    }

    @Test("credential failures map onto the adapter error surface before anything is sent")
    func credentialFailureMapping() async throws {
        let cases: [(any Error & Sendable, AdapterServiceError)] = [
            (MediaServiceError.missingAPIKey, .missingAPIKey),
            (MediaServiceError.transport("keychain locked"), .transport("keychain locked")),
            (CoreAPIGoldenOpaqueError(), .missingAPIKey),
        ]
        for (thrown, expected) in cases {
            let adapter = MessagesAdapter(
                transport: CoreAPIGolden.transport { throw thrown },
                streamTransport: SSEFixtureTransport([])
            )
            await #expect(throws: expected) { _ = try await adapter.send(Self.request) }
            await #expect(throws: expected) { _ = try await adapter.stream(Self.request) }
        }
    }

    @Test("HTTP and decoding failures from the JSON transport map to typed adapter errors")
    func sendFailureMapping() async throws {
        let json = MockMediaTransport(responses: [
            .status(402, #"{"error":{"message":"no credits"}}"#),
            .json("[]"),
        ])
        let adapter = MessagesAdapter(transport: json, streamTransport: SSEFixtureTransport([]))
        await #expect(throws: AdapterServiceError.http(status: 402, message: "no credits")) {
            _ = try await adapter.send(Self.request)
        }
        do {
            _ = try await adapter.send(Self.request)
            Issue.record("expected a decoding failure")
        } catch let error as AdapterServiceError {
            guard case .decoding = error else { Issue.record("expected .decoding, got \(error)"); return }
        }
    }

    @Test("stream transport failures: cancellation stays cancellation, others become .transport")
    func streamTransportFailureMapping() async throws {
        let offline = URLError(.notConnectedToInternet)
        let failing = MessagesAdapter(
            transport: MockMediaTransport(responses: []),
            streamTransport: CoreAPIGoldenFailingStreamTransport(error: offline)
        )
        await #expect(throws: AdapterStreamError.transport(offline.localizedDescription)) {
            _ = try await failing.stream(Self.request)
        }
        let cancelled = MessagesAdapter(
            transport: MockMediaTransport(responses: []),
            streamTransport: CoreAPIGoldenFailingStreamTransport(error: CancellationError())
        )
        await #expect(throws: CancellationError.self) { _ = try await cancelled.stream(Self.request) }
    }

    @Test("a non-2xx stream head surfaces the parsed Anthropic error envelope")
    func streamHTTPError() async throws {
        let body = #"{"type":"error","error":{"type":"invalid_request_error","message":"bad"}}"#
        let stream = SSEFixtureTransport([.init(status: 400, chunks: [Data(body.utf8)])])
        let adapter = MessagesAdapter(transport: MockMediaTransport(responses: []), streamTransport: stream)
        await #expect(throws: AdapterStreamError.http(status: 400, code: nil, errorType: "invalid_request_error", message: "bad")) {
            _ = try await adapter.stream(Self.request)
        }
    }
}

// MARK: - Responses

@Suite("Core/API golden: Responses requests")
struct CoreAPIGoldenResponsesTests {
    static let request = ResponsesAPIRequest(
        model: "openai/gpt-4o",
        input: .messages([
            .init(role: .user, content: [.inputText("Hi")]),
            .init(role: .assistant, content: [.outputText(text: "Hello", annotations: [])], id: "msg_1", status: "completed"),
            .init(role: .developer, content: [.inputText("be brief")]),
        ]),
        instructions: "inst",
        maxOutputTokens: 128,
        temperature: 0.2,
        topP: 0.8
    )

    static let body =
        #"{"input":[{"content":[{"text":"Hi","type":"input_text"}],"role":"user","type":"message"},{"content":[{"annotations":[],"text":"Hello","type":"output_text"}],"id":"msg_1","role":"assistant","status":"completed","type":"message"},{"content":[{"text":"be brief","type":"input_text"}],"role":"developer","type":"message"}],"instructions":"inst","max_output_tokens":128,"model":"openai/gpt-4o","temperature":0.2,"top_p":0.8}"#

    /// Assistant history without `id`/`status` fails body encoding.
    static let invalidHistory = ResponsesAPIRequest(
        model: "openai/gpt-4o",
        input: .messages([.init(role: .assistant, content: [.outputText(text: "x", annotations: nil)])])
    )

    @Test("non-streaming send: whole request golden")
    func sendGolden() async throws {
        let json = MockMediaTransport(responses: [.json(#"{"id":"resp_1","output":[]}"#), .json("{}")])
        let adapter = ResponsesAdapter(transport: json, streamTransport: SSEFixtureTransport([]))
        _ = try await adapter.send(Self.request)
        _ = try await adapter.send(ResponsesAPIRequest(model: "m", input: .text("q")))

        let sent = json.sentRequests()
        #expect(sent.count == 2)
        let first = try #require(sent.first)
        #expect(first.httpMethod == "POST")
        #expect(first.url?.absoluteString == "https://openrouter.ai/api/v1/responses")
        #expect(first.allHTTPHeaderFields == CoreAPIGolden.inferenceHeadersJSON)
        #expect(first.timeoutInterval == NetworkTimeouts.request)
        let actual = try CoreAPIGolden.canonical(first.httpBody)
        #expect(try actual == CoreAPIGolden.canonical(Self.body))
        let minimal = try CoreAPIGolden.canonical(sent.last?.httpBody)
        #expect(minimal == #"{"input":"q","model":"m"}"#)
    }

    @Test("streaming: whole request golden adds stream:true and the SSE Accept header")
    func streamGolden() async throws {
        let stream = SSEFixtureTransport([.init(chunks: [CoreAPIGolden.sse(#"{"type":"response.completed"}"#)])])
        let adapter = ResponsesAdapter(transport: MockMediaTransport(responses: []), streamTransport: stream)
        let events = try await CoreAPIGolden.drain(try await adapter.stream(Self.request))
        #expect(events == [.completed(nil)])

        let sent = try #require(await stream.requests.first)
        #expect(sent.httpMethod == "POST")
        #expect(sent.url?.absoluteString == "https://openrouter.ai/api/v1/responses")
        #expect(sent.allHTTPHeaderFields == CoreAPIGolden.inferenceHeadersSSE)
        #expect(sent.timeoutInterval == NetworkTimeouts.request)
        let expected = String(Self.body.dropLast()) + #","stream":true}"#
        let actual = try CoreAPIGolden.canonical(sent.httpBody)
        #expect(try actual == CoreAPIGolden.canonical(expected))
    }

    @Test("the credential is read before the body is encoded; nothing is sent on either failure")
    func failurePrecedence() async throws {
        let noKey = ResponsesAdapter(
            transport: CoreAPIGolden.transport { throw MediaServiceError.missingAPIKey },
            streamTransport: SSEFixtureTransport([])
        )
        await #expect(throws: AdapterServiceError.missingAPIKey) { _ = try await noKey.send(Self.invalidHistory) }
        await #expect(throws: AdapterServiceError.missingAPIKey) { _ = try await noKey.stream(Self.invalidHistory) }

        let json = MockMediaTransport(responses: [])
        let stream = SSEFixtureTransport([])
        let keyed = ResponsesAdapter(transport: json, streamTransport: stream)
        let invalid = AdapterServiceError.invalidRequest("assistant history messages require id and status")
        await #expect(throws: invalid) { _ = try await keyed.send(Self.invalidHistory) }
        await #expect(throws: invalid) { _ = try await keyed.stream(Self.invalidHistory) }
        #expect(json.sentCount() == 0)
        #expect(await stream.requests.isEmpty)
    }

    @Test("stream transport failures: cancellation stays cancellation, others become .transport")
    func streamTransportFailureMapping() async throws {
        let offline = URLError(.timedOut)
        let failing = ResponsesAdapter(
            transport: MockMediaTransport(responses: []),
            streamTransport: CoreAPIGoldenFailingStreamTransport(error: offline)
        )
        await #expect(throws: AdapterStreamError.transport(offline.localizedDescription)) {
            _ = try await failing.stream(Self.request)
        }
        let cancelled = ResponsesAdapter(
            transport: MockMediaTransport(responses: []),
            streamTransport: CoreAPIGoldenFailingStreamTransport(error: CancellationError())
        )
        await #expect(throws: CancellationError.self) { _ = try await cancelled.stream(Self.request) }
    }

    @Test("a non-2xx stream head surfaces the parsed Responses error envelope")
    func streamHTTPError() async throws {
        let body = #"{"error":{"code":"invalid_prompt","message":"nope"}}"#
        let stream = SSEFixtureTransport([.init(status: 400, chunks: [Data(body.utf8)])])
        let adapter = ResponsesAdapter(transport: MockMediaTransport(responses: []), streamTransport: stream)
        await #expect(throws: AdapterStreamError.http(status: 400, code: "invalid_prompt", errorType: nil, message: "nope")) {
            _ = try await adapter.stream(Self.request)
        }
    }
}

// MARK: - Batch

@Suite("Core/API golden: Batch requests")
struct CoreAPIGoldenBatchTests {
    static let authOnly = ["Authorization": "Bearer test-key", "X-OpenRouter-Title": "ORB"]
    static let record = #"{"id":"batch_abc","status":"validating"}"#

    @Test("submit: whole request golden with exact envelope bytes")
    func submitGolden() async throws {
        let mock = MockMediaTransport(responses: [.json(Self.record)])
        let adapter = BatchAdapter(transport: mock)
        _ = try await adapter.submit(
            BatchEnvelope(
                endpoint: .messages,
                model: "anthropic/claude-sonnet-4",
                requests: [
                    BatchRequestItem(
                        customID: "a/1",
                        body: .object([
                            "max_tokens": .number(8),
                            "messages": .array([.object(["role": .string("user"), "content": .string("Hi \"q\"")])]),
                        ])
                    )
                ]
            ))
        let sent = try #require(mock.sentRequests().first)
        #expect(sent.httpMethod == "POST")
        #expect(sent.url?.absoluteString == "https://openrouter.ai/api/v1/batches")
        #expect(sent.allHTTPHeaderFields == Self.authOnly.merging(["Content-Type": "application/json"]) { $1 })
        #expect(sent.timeoutInterval == NetworkTimeouts.request)
        let body = try #require(sent.httpBody)
        #expect(
            String(decoding: body, as: UTF8.self)
                == #"{"endpoint":"/v1/messages","model":"anthropic/claude-sonnet-4","requests":[{"custom_id":"a/1","body":{"max_tokens":8,"messages":[{"content":"Hi \"q\"","role":"user"}]}}]}"#
        )
    }

    @Test("get, list and delete: whole request goldens carry no body and no Content-Type")
    func readAndDeleteGoldens() async throws {
        let mock = MockMediaTransport(responses: [
            .json(Self.record),
            .json(#"{"object":"list","data":[]}"#),
            .json(#"{"id":"batch_abc","object":"batch.deleted"}"#),
        ])
        let adapter = BatchAdapter(transport: mock)
        _ = try await adapter.batch(id: "a b")
        _ = try await adapter.list(
            limit: 5,
            after: "batch_x",
            statuses: [.completed, .failed],
            createdAfter: "1700000000",
            createdBefore: "2026-01-01T00:00:00Z"
        )
        _ = try await adapter.delete(id: "batch_abc")

        let sent = mock.sentRequests()
        #expect(sent.map(\.httpMethod) == ["GET", "GET", "DELETE"])
        #expect(
            sent.map { $0.url?.absoluteString ?? "" } == [
                "https://openrouter.ai/api/v1/batches/a%20b",
                "https://openrouter.ai/api/v1/batches?limit=5&after=batch_x&status=completed&status=failed&created_after=1700000000&created_before=2026-01-01T00:00:00Z",
                "https://openrouter.ai/api/v1/batches/batch_abc",
            ])
        for request in sent {
            #expect(request.allHTTPHeaderFields == Self.authOnly)
            #expect(request.httpBody == nil)
            #expect(request.timeoutInterval == NetworkTimeouts.request)
        }
    }

    @Test("local failures: URL policy throws raw, any credential failure is .missingAPIKey")
    func localFailures() async throws {
        let mock = MockMediaTransport(responses: [])
        await #expect(throws: AdapterURLError.untrustedURL("a/b")) { _ = try await BatchAdapter(transport: mock).batch(id: "a/b") }
        await #expect(throws: AdapterURLError.untrustedURL("..")) { _ = try await BatchAdapter(transport: mock).delete(id: "..") }
        #expect(mock.sentCount() == 0)

        for thrown in [MediaServiceError.transport("kc"), MediaServiceError.missingAPIKey] as [any Error & Sendable] {
            let adapter = BatchAdapter(transport: CoreAPIGolden.transport { throw thrown })
            await #expect(throws: BatchAdapterError.missingAPIKey) { _ = try await adapter.batch(id: "batch_abc") }
            await #expect(throws: BatchAdapterError.missingAPIKey) { _ = try await adapter.list() }
        }
    }

    @Test("status mapping: 402 on GET withholds results, 409 on DELETE is in-flight, others stay .http")
    func statusMapping() async throws {
        let mock = MockMediaTransport(responses: [
            .status(402, #"{"error":{"message":"pay"}}"#),
            .status(409, #"{"error":{"message":"busy"}}"#),
            .status(402, #"{"error":{"message":"pay"}}"#),
            .status(409, #"{"error":{"message":"busy"}}"#),
        ])
        let adapter = BatchAdapter(transport: mock)
        await #expect(throws: BatchAdapterError.paymentRequired(batchID: "b1", message: "pay")) { _ = try await adapter.batch(id: "b1") }
        await #expect(throws: BatchAdapterError.inFlightBatchDeletion(batchID: "b1")) { _ = try await adapter.delete(id: "b1") }
        await #expect(throws: BatchAdapterError.http(status: 402, message: "pay")) { _ = try await adapter.delete(id: "b1") }
        await #expect(throws: BatchAdapterError.http(status: 409, message: "busy")) { _ = try await adapter.list() }
    }
}

// MARK: - Management

@Suite("Core/API golden: Management requests")
struct CoreAPIGoldenManagementTests {
    private func makeService(
        responses: [MockManagementTransport.MockResponse] = [],
        configured: Bool = true
    ) -> (ManagementService, MockManagementTransport) {
        let mock = MockManagementTransport(responses: responses)
        let store = InMemoryCredentialStore()
        if configured {
            _ = store.saveSecret("management-secret", forReference: CredentialRole.management.keychainAccount)
        }
        let service = ManagementService(
            profile: CredentialProfile(managementKeyReference: CredentialRole.management.keychainAccount),
            secretStore: store,
            dataLoader: { try await mock.data(for: $0) }
        )
        return (service, mock)
    }

    @Test("GET reads: whole request goldens")
    func readGoldens() async throws {
        let (service, mock) = makeService(responses: [.json(#"{"data":[]}"#), .json("{}")])
        _ = try await service.getKeys(includeDisabled: true, offset: 10, workspaceID: "ws")
        _ = try? await service.getKey(hash: "a b")

        let sent = mock.sentRequests()
        #expect(
            sent.map { $0.url?.absoluteString ?? "" } == [
                "https://openrouter.ai/api/v1/keys?include_disabled=true&offset=10&workspace_id=ws",
                "https://openrouter.ai/api/v1/keys/a%20b",
            ])
        for request in sent {
            #expect(request.httpMethod == "GET")
            #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer management-secret", "X-OpenRouter-Title": "ORB"])
            #expect(request.httpBody == nil)
            #expect(request.timeoutInterval == NetworkTimeouts.request)
        }
    }

    @Test("local failures: URL policy before credential, nothing sent")
    func localFailures() async throws {
        let (service, mock) = makeService(configured: false)
        await #expect(throws: ManagementServiceError.untrustedURL("a/b")) { _ = try await service.getKey(hash: "a/b") }
        await #expect(throws: ManagementServiceError.managementKeyRequired) { _ = try await service.getKeys() }
        #expect(mock.sentCount() == 0)
    }
}

// MARK: - Error surfaces

@Suite("Core/API golden: error mapping and messages")
struct CoreAPIGoldenErrorTests {
    static let media: [MediaServiceError] = [
        .missingAPIKey, .invalidPath("p"), .invalidUpload("u"), .deleteNotConfirmed("d"),
        .resumeUnavailable("r"), .untrustedURL("x"), .http(status: 418, message: "m"),
        .transport("t"), .decoding("c"),
    ]

    @Test("MediaServiceError maps identically onto the adapter and batch error surfaces")
    func mediaErrorMapping() {
        #expect(
            Self.media.map(AdapterServiceError.from) == [
                .missingAPIKey, .invalidRequest("p"), .invalidRequest("u"), .invalidRequest("d"),
                .invalidRequest("r"), .untrustedURL("x"), .http(status: 418, message: "m"),
                .transport("t"), .decoding("c"),
            ])
        #expect(
            Self.media.map(BatchAdapter.map) == [
                .missingAPIKey, .invalidEnvelope("p"), .invalidEnvelope("u"), .invalidEnvelope("d"),
                .invalidEnvelope("r"), .untrustedURL("x"), .http(status: 418, message: "m"),
                .transport("t"), .decoding("c"),
            ])
    }

    @Test("adapter service error messages are unchanged")
    func adapterServiceMessages() {
        let cases: [(AdapterServiceError, String)] = [
            (.missingAPIKey, "An OpenRouter API key is required."),
            (.invalidRequest("bad"), "Could not encode the request: bad"),
            (.untrustedURL("u"), "Refusing to attach credentials to untrusted URL: u"),
            (.http(status: 401, message: "m"), "OpenRouter rejected the API key. Check it in Settings → Accounts & Keys. m"),
            (.http(status: 402, message: "m"), "OpenRouter credits are exhausted. m"),
            (.http(status: 429, message: "m"), "OpenRouter rate limit reached. m"),
            (.http(status: 503, message: "m"), "OpenRouter is temporarily unavailable (HTTP 503). m"),
            (.http(status: 403, message: "m"), "OpenRouter HTTP 403: m"),
            (.transport("t"), "Network error while contacting OpenRouter: t"),
            (.decoding("d"), "Could not decode the OpenRouter response: d"),
        ]
        for (error, message) in cases { #expect(error.errorDescription == message) }
    }

    @Test("batch error messages are unchanged")
    func batchMessages() {
        let cases: [(BatchAdapterError, String)] = [
            (.invalidEnvelope("e"), "Invalid batch envelope: e"),
            (.untrustedURL("u"), "Refusing to attach credentials to untrusted URL: u"),
            (.missingAPIKey, "An OpenRouter API key is required."),
            (.http(status: 401, message: "m"), "OpenRouter rejected the API key. Check it in Settings → Accounts & Keys. m"),
            (.http(status: 402, message: "m"), "OpenRouter credits are exhausted. m"),
            (.http(status: 429, message: "m"), "OpenRouter rate limit reached. m"),
            (.http(status: 500, message: "m"), "OpenRouter is temporarily unavailable (HTTP 500). m"),
            (.http(status: 400, message: "m"), "OpenRouter HTTP 400: m"),
            (
                .inFlightBatchDeletion(batchID: "b"),
                "Batch b is still in flight and cannot be deleted. Deletion is not cancellation; wait for a terminal status."
            ),
            (
                .paymentRequired(batchID: "b", message: "m"),
                "Results for batch b are withheld until the batch charge is covered. Add credits to unlock them; the batch will not run again. m"
            ),
            (.transport("t"), "Network error while contacting OpenRouter: t"),
            (.decoding("d"), "Could not decode the OpenRouter batch response: d"),
        ]
        for (error, message) in cases { #expect(error.errorDescription == message) }
    }

    @Test("management error messages are unchanged (no inference-key hints on 401/402)")
    func managementMessages() {
        let cases: [(ManagementServiceError, String)] = [
            (
                .managementKeyRequired,
                "Management key required. This account operation needs a management key — add one in Settings → Accounts & Keys. Your inference key still works for chat."
            ),
            (
                .managementKeyRejected(status: 403, message: "m"),
                "OpenRouter rejected the management key (HTTP 403). Check the key in Account, or its scopes if this specific read is not entitled. m"
            ),
            (.invalidRequest("r"), "Could not build the management request: r"),
            (.untrustedURL("u"), "Refusing to attach credentials to untrusted URL: u"),
            (.http(status: 401, message: "m"), "OpenRouter HTTP 401: m"),
            (.http(status: 402, message: "m"), "OpenRouter HTTP 402: m"),
            (.http(status: 429, message: "m"), "OpenRouter rate limit reached. m"),
            (.http(status: 599, message: "m"), "OpenRouter is temporarily unavailable (HTTP 599). m"),
            (.http(status: 404, message: "m"), "OpenRouter HTTP 404: m"),
            (.transport("t"), "Network error while contacting OpenRouter: t"),
            (.decoding("d"), "Could not decode the OpenRouter management response: d"),
        ]
        for (error, message) in cases { #expect(error.errorDescription == message) }
    }

    @Test("URL-policy and stream error messages are unchanged")
    func urlAndStreamMessages() {
        #expect(AdapterURLError.untrustedURL("u").errorDescription == "Refusing to attach credentials to untrusted URL: u")
        let cases: [(AdapterStreamError, String)] = [
            (.nonHTTPResponse, "OpenRouter returned a non-HTTP response."),
            (.http(status: 401, code: "c", errorType: "t", message: "m"), "OpenRouter HTTP 401: m"),
            (.malformedEvent("raw"), "Malformed OpenRouter stream event: raw"),
            (.eventTooLarge(limit: 9), "OpenRouter stream event exceeded 9 bytes."),
            (.incompleteEventAtEOF("raw"), "OpenRouter stream ended inside an event: raw"),
            (.abruptEOF, "OpenRouter stream ended before a terminal event."),
            (.transport("t"), "Network error while contacting OpenRouter: t"),
        ]
        for (error, message) in cases { #expect(error.errorDescription == message) }
    }
}

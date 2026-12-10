import Foundation
import Synchronization

package struct OpenRouterRequest: Sendable {
    package let apiKey: String
    package let model: String
    package let messages: [AgentAPIMessage]
    package var tools: [AgentToolDefinition]? = nil
    package var toolChoice: String? = nil
    var settings = GenerationSettings()

    /// Convenience for the common case, and source compatibility for the
    /// existing call sites that only ever set temperature and max tokens.
    package init(
        apiKey: String,
        model: String,
        messages: [AgentAPIMessage],
        tools: [AgentToolDefinition]? = nil,
        toolChoice: String? = nil,
        temperature: Double = 0.7,
        maxTokens: Int? = nil
    ) {
        self.apiKey = apiKey
        self.model = model
        self.messages = messages
        self.tools = tools
        self.toolChoice = toolChoice
        var settings = GenerationSettings()
        settings.temperature = temperature
        settings.maxTokens = maxTokens
        self.settings = settings
    }

    package init(
        apiKey: String,
        model: String,
        messages: [AgentAPIMessage],
        tools: [AgentToolDefinition]? = nil,
        toolChoice: String? = nil,
        settings: GenerationSettings
    ) {
        self.apiKey = apiKey
        self.model = model
        self.messages = messages
        self.tools = tools
        self.toolChoice = toolChoice
        self.settings = settings
    }
}

package protocol OpenRouterClientProtocol: Sendable {
    func stream(_ request: OpenRouterRequest) async throws -> AsyncThrowingStream<OpenRouterStreamEvent, Error>
}

package struct HTTPStreamResponse: Sendable {
    let response: URLResponse
    let body: AsyncThrowingStream<Data, Error>
}

package protocol HTTPStreamingTransport: Sendable {
    func bytes(for request: URLRequest) async throws -> HTTPStreamResponse
}

package struct OpenRouterRetryPolicy: Sendable {
    var maxRetries: Int = 2
    var baseDelay: Duration = .milliseconds(500)
    var maxDelay: Duration = .seconds(8)
    /// Fractional randomization around the exponential delay (0...1).
    var jitter: Double = 0.2
}

package enum OpenRouterClientError: Error, Equatable, LocalizedError {
    case invalidRequest(String)
    case nonHTTPResponse
    case http(status: Int, message: String, retryAfter: TimeInterval?)
    case abruptEOF
    case idleTimeout
    case transport(String)

    package var errorDescription: String? {
        switch self {
        case .invalidRequest(let message): return "Could not encode OpenRouter request: \(message)"
        case .nonHTTPResponse: return "OpenRouter returned a non-HTTP response."
        case .http(let status, let message, let retryAfter):
            switch status {
            case 401: return "OpenRouter rejected the API key. Check it in Settings → Accounts & Keys. \(message)"
            case 402: return "OpenRouter credits are exhausted. Add credits, then try again. \(message)"
            case 408: return "OpenRouter timed out before streaming began. \(message)"
            case 429:
                let seconds = retryAfter.flatMap { value -> Int? in
                    guard value.isFinite, value >= 0 else { return nil }
                    return Int(exactly: ceil(value))
                }
                let retry = seconds.map { " Try again in about \($0) seconds." } ?? " Try again shortly."
                return "OpenRouter rate limit reached.\(retry) \(message)"
            case 500...599: return "OpenRouter or the selected provider is temporarily unavailable (HTTP \(status)). \(message)"
            default: return "OpenRouter HTTP \(status): \(message)"
            }
        case .abruptEOF: return "OpenRouter stream ended before a terminal event."
        case .idleTimeout: return "OpenRouter stream became idle."
        case .transport(let message): return "Network error while contacting OpenRouter: \(message)"
        }
    }
}

/// Streams an HTTP body as whole network chunks via `URLSessionDataDelegate`.
///
/// The previous implementation iterated `URLSession.bytes` one `UInt8` at a
/// time and re-buffered into 4 KB blocks. That cost an async suspension per
/// byte and, worse, withheld completed SSE events until 4 KB had accumulated —
/// so short deltas from fast models sat in the buffer instead of rendering.
/// `urlSession(_:dataTask:didReceive:)` hands us each chunk exactly as it
/// arrives off the socket, which is both far cheaper and immediate.
final class URLSessionStreamingTransport: NSObject, HTTPStreamingTransport, URLSessionDataDelegate, Sendable {
    private struct State {
        var continuations: [Int: AsyncThrowingStream<Data, Error>.Continuation] = [:]
        var responders: [Int: CheckedContinuation<URLResponse, Error>] = [:]
    }
    private let state = Mutex(State())
    /// Created on first use because the session needs `self` as its
    /// delegate. Guarded so concurrent first requests share one session.
    private let sessionStore = Mutex<URLSession?>(nil)
    private var session: URLSession {
        sessionStore.withLock { stored in
            if let stored { return stored }
            let created = URLSession(configuration: OpenRouterClient.makeConfiguration(), delegate: self, delegateQueue: nil)
            stored = created
            return created
        }
    }

    override init() { super.init() }

    /// The transport every default-constructed `OpenRouterClient` uses. A
    /// session with a delegate lives until it is invalidated, so a transport
    /// per client leaked one session (and its connection pool) for every
    /// `web_search`, `view_image` and Enhance Prompt call.
    static let shared = URLSessionStreamingTransport()

    func bytes(for request: URLRequest) async throws -> HTTPStreamResponse {
        let task = session.dataTask(with: request)
        let identifier = task.taskIdentifier

        let body = AsyncThrowingStream<Data, Error>(bufferingPolicy: .unbounded) { continuation in
            state.withLock { $0.continuations[identifier] = continuation }
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                self?.clear(identifier)
            }
        }

        // Await the response head so a non-2xx status can be surfaced before
        // any body is consumed.
        // A Task cancelled while waiting for response headers has no body
        // consumer yet, so body.onTermination cannot be its cancellation path.
        // Both the delegate and the cancellation handler remove the responder
        // under one lock; exactly one of them may resume the continuation.
        let response: URLResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.responders[identifier] = continuation }
                if Task.isCancelled {
                    cancelWaitingForResponse(identifier, task: task)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            self.cancelWaitingForResponse(identifier, task: task)
        }
        try Task.checkCancellation()
        return .init(response: response, body: body)
    }

    private func cancelWaitingForResponse(_ identifier: Int, task: URLSessionDataTask) {
        task.cancel()
        let (responder, body) = state.withLock {
            ($0.responders.removeValue(forKey: identifier), $0.continuations.removeValue(forKey: identifier))
        }
        responder?.resume(throwing: CancellationError())
        body?.finish(throwing: CancellationError())
    }

    private func clear(_ identifier: Int) {
        state.withLock {
            $0.continuations[identifier] = nil
            $0.responders[identifier] = nil
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let responder = state.withLock { $0.responders.removeValue(forKey: dataTask.taskIdentifier) }
        responder?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let continuation = state.withLock { $0.continuations[dataTask.taskIdentifier] }
        continuation?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, responder) = state.withLock {
            ($0.continuations.removeValue(forKey: task.taskIdentifier), $0.responders.removeValue(forKey: task.taskIdentifier))
        }

        // A failure before the response head must fail the awaiting caller.
        if let responder {
            responder.resume(throwing: error ?? OpenRouterClientError.nonHTTPResponse)
        }
        if let error {
            let isCancellation = (error as? URLError)?.code == .cancelled
            continuation?.finish(throwing: isCancellation ? CancellationError() : error)
        } else {
            continuation?.finish()
        }
    }
}

package final class OpenRouterClient: OpenRouterClientProtocol, Sendable {
    package typealias Sleeper = @Sendable (Duration) async throws -> Void

    /// Shared by the streaming transport. Long-lived SSE connections must not
    /// be killed by the resource timeout, and an offline send must fail fast:
    /// waiting for connectivity suspends the request timeout, so it would sit
    /// in "Connecting…" for up to the one-hour resource timeout instead of
    /// handing the error to the bounded not-connected retry below.
    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = NetworkTimeouts.request
        configuration.timeoutIntervalForResource = 3_600
        configuration.waitsForConnectivity = false
        // Streaming is latency-critical, so bypass any URL cache entirely.
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return configuration
    }

    private let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    private let transport: any HTTPStreamingTransport
    private let maxErrorBodyBytes: Int
    private let retryPolicy: OpenRouterRetryPolicy
    private let sleeper: Sleeper
    private let idleTimeout: Duration?
    private let finishGraceTimeout: Duration?

    package init(
        transport: any HTTPStreamingTransport = URLSessionStreamingTransport.shared,
        maxErrorBodyBytes: Int = 16_384,
        retryPolicy: OpenRouterRetryPolicy = .init(),
        sleeper: @escaping Sleeper = { try await Task.sleep(for: $0) },
        idleTimeout: Duration? = .seconds(60),
        finishGraceTimeout: Duration? = .seconds(1)
    ) {
        self.transport = transport
        self.maxErrorBodyBytes = maxErrorBodyBytes
        self.retryPolicy = retryPolicy
        self.sleeper = sleeper
        self.idleTimeout = idleTimeout
        self.finishGraceTimeout = finishGraceTimeout
    }

    package func stream(_ request: OpenRouterRequest) async throws -> AsyncThrowingStream<OpenRouterStreamEvent, Error> {
        // The user-configured request timeout governs the full setup window
        // (connect + headers + first byte); capping it below the configured
        // value would silently defeat the setting for slow upstream models.
        var urlRequest = URLRequest(url: endpoint, timeoutInterval: NetworkTimeouts.request)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("Bearer \(request.apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        // F12: no HTTP-Referer until an owner-approved URL exists.
        urlRequest.setValue("ORB", forHTTPHeaderField: "X-OpenRouter-Title")
        do {
            urlRequest.httpBody = try OpenRouterRequestEncoder.encodeBody(request, stream: true)
        } catch {
            throw OpenRouterClientError.invalidRequest(error.localizedDescription)
        }

        // Signpost interval: request → first token → finish. Never logs the
        // body, headers, or key; the model ID is public catalog data.
        let requestStart = ContinuousClock.now
        let signpostID = ORBLog.signposter.makeSignpostID()
        let interval = ORBLog.signposter.beginInterval("stream", id: signpostID)
        let model = request.model
        ORBLog.network.info("request start model=\(model, privacy: .public) tools=\(request.tools?.count ?? 0, privacy: .public)")
        let raw: HTTPStreamResponse
        do {
            raw = try await initialResponse(for: urlRequest, apiKey: request.apiKey)
        } catch {
            var failedStatus = 0
            if case OpenRouterClientError.http(let status, _, _) = error { failedStatus = status }
            // swift-format-ignore
            ORBLog.network.error("request failed model=\(model, privacy: .public) status=\(failedStatus, privacy: .public) error=\(ORBLog.kind(of: error), privacy: .public) after \(ORBLog.milliseconds(since: requestStart), privacy: .public) ms")
            ORBLog.signposter.endInterval("stream", interval, "failed")
            throw error
        }
        let status = (raw.response as? HTTPURLResponse)?.statusCode ?? 0
        // swift-format-ignore
        ORBLog.network.info("response status=\(status, privacy: .public) model=\(model, privacy: .public) after \(ORBLog.milliseconds(since: requestStart), privacy: .public) ms")

        return AsyncThrowingStream { continuation in
            let producer = Task {
                var decoder = ServerSentEventDecoder()
                var terminal = false
                var sawPrimaryFinish = false
                var finishDeadline: ContinuousClock.Instant?
                var sawFirstToken = false
                var finishReason: String?
                var outcome = "complete"
                defer {
                    // swift-format-ignore
                    ORBLog.stream.info("stream end model=\(model, privacy: .public) outcome=\(outcome, privacy: .public) finish=\(finishReason ?? "none", privacy: .public) after \(ORBLog.milliseconds(since: requestStart), privacy: .public) ms")
                    ORBLog.signposter.endInterval("stream", interval)
                }
                do {
                    let iterator = StreamBodyIterator(raw.body)
                    streamLoop: while true {
                        let timeout: Duration?
                        if let finishDeadline {
                            let remaining = ContinuousClock.now.duration(to: finishDeadline)
                            guard remaining > .zero else { break streamLoop }
                            timeout = remaining
                        } else {
                            timeout = sawPrimaryFinish ? finishGraceTimeout : idleTimeout
                        }
                        let fragment: Data?
                        do {
                            fragment = try await nextFragment(
                                from: iterator,
                                timeout: timeout
                            )
                        } catch OpenRouterClientError.idleTimeout where sawPrimaryFinish {
                            break streamLoop
                        }
                        guard let fragment else { break }
                        try Task.checkCancellation()
                        for decodedEvent in try decoder.consume(fragment) {
                            let event = sanitized(decodedEvent, secret: request.apiKey)
                            if !sawFirstToken, event.isFirstTokenCandidate {
                                sawFirstToken = true
                                ORBLog.signposter.emitEvent("first token", id: signpostID)
                                // swift-format-ignore
                                ORBLog.stream.info("first token model=\(model, privacy: .public) after \(ORBLog.milliseconds(since: requestStart), privacy: .public) ms")
                            }
                            if case .done = event { terminal = true }
                            if case .finishReason(let choice, let reason) = event, choice == 0 {
                                finishReason = reason
                                sawPrimaryFinish = true
                                if finishDeadline == nil, let finishGraceTimeout {
                                    finishDeadline = ContinuousClock.now.advanced(by: finishGraceTimeout)
                                }
                            }
                            if case .apiError = event { terminal = true; outcome = "apiError" }
                            continuation.yield(event)
                        }
                        if terminal { break streamLoop }
                    }
                    if terminal {
                        continuation.finish()
                    } else if sawPrimaryFinish {
                        // A trailing usage event cut off by the grace deadline
                        // must not turn a complete answer into an error.
                        continuation.finish()
                    } else {
                        outcome = "abruptEOF"
                        _ = try decoder.finish()
                        continuation.finish(throwing: OpenRouterClientError.abruptEOF)
                    }
                } catch is CancellationError {
                    outcome = "cancelled"
                    continuation.finish(throwing: CancellationError())
                } catch {
                    outcome = ORBLog.kind(of: error)
                    continuation.finish(throwing: sanitized(error, secret: request.apiKey))
                }
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
    }

    private func nextFragment(from iterator: StreamBodyIterator, timeout: Duration?) async throws -> Data? {
        guard let timeout else { return try await iterator.next() }
        return try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask { try await iterator.next() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw OpenRouterClientError.idleTimeout
            }
            guard let result = try await group.next() else { return nil }
            group.cancelAll()
            return result
        }
    }

    private func redacted(_ text: String, secret: String) -> String {
        secret.isEmpty ? text : text.replacingOccurrences(of: secret, with: "[REDACTED]")
    }

    private func sanitized(_ event: OpenRouterStreamEvent, secret: String) -> OpenRouterStreamEvent {
        guard case .apiError(let error) = event else { return event }
        return .apiError(
            .init(
                code: error.code,
                message: redacted(error.message, secret: secret),
                errorType: error.errorType.map { redacted($0, secret: secret) },
                providerName: error.providerName.map { redacted($0, secret: secret) }
            ))
    }

    private func sanitized(_ error: Error, secret: String) -> Error {
        switch error {
        case OpenRouterStreamError.malformedEvent(let raw):
            return OpenRouterStreamError.malformedEvent(redacted(raw, secret: secret))
        case OpenRouterStreamError.incompleteEventAtEOF(let raw):
            return OpenRouterStreamError.incompleteEventAtEOF(redacted(raw, secret: secret))
        case let typed as OpenRouterStreamError:
            return typed
        case let typed as OpenRouterClientError:
            return typed
        default:
            return OpenRouterClientError.transport(redacted(error.localizedDescription, secret: secret))
        }
    }

    private func initialResponse(for request: URLRequest, apiKey: String) async throws -> HTTPStreamResponse {
        var retry = 0
        while true {
            try Task.checkCancellation()
            let raw: HTTPStreamResponse
            do {
                raw = try await transport.bytes(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if retry < retryPolicy.maxRetries, isTransientTransport(error) {
                    ORBLog.network.notice("request retry \(retry + 1, privacy: .public) after transport error \(ORBLog.kind(of: error), privacy: .public)")
                    if let delay = backoff(for: retry, retryAfter: nil) { try await sleeper(delay) }
                    retry += 1
                    continue
                }
                throw OpenRouterClientError.transport(redacted(error.localizedDescription, secret: apiKey))
            }

            guard let response = raw.response as? HTTPURLResponse else {
                throw OpenRouterClientError.nonHTTPResponse
            }
            guard !(200..<300).contains(response.statusCode) else { return raw }

            var body = Data()
            do {
                for try await chunk in raw.body {
                    let remaining = max(0, maxErrorBodyBytes - body.count)
                    if remaining > 0 { body.append(chunk.prefix(remaining)) }
                    if body.count >= maxErrorBodyBytes { break }
                }
            } catch { /* the status remains the primary failure */  }
            let decoded = try? JSONDecoder().decode(ErrorEnvelope.self, from: body)
            let fallback = String(decoding: body, as: UTF8.self)
            let message = redacted(decoded?.error.message ?? fallback, secret: apiKey)
            let retryAfter = parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))
            let failure = OpenRouterClientError.http(
                status: response.statusCode,
                message: String(message.prefix(maxErrorBodyBytes)),
                retryAfter: retryAfter
            )
            if retry < retryPolicy.maxRetries, isTransientStatus(response.statusCode) {
                ORBLog.network.notice("request retry \(retry + 1, privacy: .public) after status \(response.statusCode, privacy: .public)")
                // A hint longer than ORB will wait ends the retries with the
                // real failure: its status, the server's message and the hint.
                guard let delay = backoff(for: retry, retryAfter: retryAfter) else { throw failure }
                try await sleeper(delay)
                retry += 1
                continue
            }
            throw failure
        }
    }

    private func isTransientStatus(_ status: Int) -> Bool {
        [408, 429, 502, 503, 504].contains(status)
    }

    private func isTransientTransport(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return [
            .timedOut, .cannotFindHost, .cannotConnectToHost,
            .dnsLookupFailed, .networkConnectionLost, .notConnectedToInternet,
        ].contains(urlError.code)
    }

    /// Nil when the server asked for a longer wait than `maxDelay`.
    private func backoff(for retry: Int, retryAfter: TimeInterval?) -> Duration? {
        // A server-supplied Retry-After is a hint, not an instruction: honour
        // it up to maxDelay, and fail immediately rather than parking the run
        // behind an unbounded server-side number (or trapping on a
        // non-finite one while building a Duration).
        if let retryAfter {
            guard retryAfter.isFinite, retryAfter <= retryPolicy.maxDelay.timeInterval else { return nil }
            return .seconds(max(0, retryAfter))
        }
        let base = retryPolicy.baseDelay.timeInterval * pow(2, Double(retry))
        let capped = min(base, retryPolicy.maxDelay.timeInterval)
        let spread = capped * min(max(retryPolicy.jitter, 0), 1)
        let randomized = spread == 0 ? capped : Double.random(in: (capped - spread)...(capped + spread))
        return .seconds(max(0, randomized))
    }

    private func parseRetryAfter(_ value: String?) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = TimeInterval(value) {
            guard seconds.isFinite else { return nil }
            return max(0, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }
}

extension Duration {
    fileprivate var timeInterval: TimeInterval {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1_000_000_000_000_000_000
    }
}

private actor StreamBodyIterator {
    private var iterator: AsyncThrowingStream<Data, Error>.Iterator

    init(_ body: AsyncThrowingStream<Data, Error>) {
        iterator = body.makeAsyncIterator()
    }

    func next() async throws -> Data? {
        var local = iterator
        // Pass the actor's isolation so the non-Sendable iterator never
        // leaves it (plain `next()` would run it on the concurrent executor).
        let value = try await local.next(isolation: self)
        iterator = local
        return value
    }
}

/// Testable seam over the private body type so the exact wire format can be
/// asserted without performing a network request.
enum OpenRouterRequestEncoder {
    static func encodeBody(_ request: OpenRouterRequest, stream: Bool) throws -> Data {
        try JSONEncoder().encode(RequestBody(request, stream: stream))
    }
}

/// Encodes the OpenRouter chat-completions body.
///
/// Written as a manual `encode(to:)` because the API distinguishes "parameter
/// omitted" from "parameter sent with a default value" — omitted lets the
/// provider apply its own default and keeps provider-side cache keys stable.
/// A synthesized encoder with optional properties would be close, but the
/// nested `reasoning`/`provider`/`plugins` objects need conditional shaping.
private struct RequestBody: Encodable {
    let request: OpenRouterRequest
    let stream: Bool

    init(_ request: OpenRouterRequest, stream: Bool = true) {
        self.request = request
        self.stream = stream
    }

    enum CodingKeys: String, CodingKey {
        case model, messages, tools, temperature, stream, seed, stop, models
        case reasoning, provider, transforms, plugins, logprobs, usage
        case toolChoice = "tool_choice"
        case maxTokens = "max_tokens"
        case maxCompletionTokens = "max_completion_tokens"
        case streamOptions = "stream_options"
        case topP = "top_p"
        case topK = "top_k"
        case frequencyPenalty = "frequency_penalty"
        case presencePenalty = "presence_penalty"
        case repetitionPenalty = "repetition_penalty"
        case minP = "min_p"
        case topA = "top_a"
        case logitBias = "logit_bias"
        case topLogprobs = "top_logprobs"
        case parallelToolCalls = "parallel_tool_calls"
        case responseFormat = "response_format"
        case serviceTier = "service_tier"
        case sessionId = "session_id"
        case user, modalities
        case imageConfig = "image_config"
    }

    func encode(to encoder: Encoder) throws {
        // Strict validation: a malformed required constraint (e.g. a broken
        // JSON Schema) must abort the request, never silently drop the user's
        // structured-output requirement and send an unconstrained paid call.
        let settings = try request.settings.validatedStrict()
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encode(request.model, forKey: .model)
        try container.encode(request.messages, forKey: .messages)
        try container.encode(stream, forKey: .stream)
        try container.encodeIfPresent(request.tools, forKey: .tools)
        try container.encodeIfPresent(request.toolChoice, forKey: .toolChoice)

        if settings.includeUsageAccounting {
            // Two distinct mechanisms: `stream_options` makes the final SSE
            // chunk carry a usage block, while `usage.include` is what actually
            // enables OpenRouter's cost accounting. Without the latter, `cost`
            // comes back nil and the UI can only show token counts.
            if stream {
                try container.encode(StreamOptions(includeUsage: true), forKey: .streamOptions)
            }
            try container.encode(UsageAccounting(include: true), forKey: .usage)
        }

        try container.encodeIfPresent(settings.temperature, forKey: .temperature)
        try container.encodeIfPresent(settings.topP, forKey: .topP)
        try container.encodeIfPresent(settings.topK, forKey: .topK)
        try container.encodeIfPresent(settings.frequencyPenalty, forKey: .frequencyPenalty)
        try container.encodeIfPresent(settings.presencePenalty, forKey: .presencePenalty)
        try container.encodeIfPresent(settings.repetitionPenalty, forKey: .repetitionPenalty)
        try container.encodeIfPresent(settings.minP, forKey: .minP)
        try container.encodeIfPresent(settings.topA, forKey: .topA)
        try container.encodeIfPresent(settings.seed, forKey: .seed)
        try container.encodeIfPresent(settings.maxTokens, forKey: .maxTokens)
        try container.encodeIfPresent(settings.maxCompletionTokens, forKey: .maxCompletionTokens)
        try container.encodeIfPresent(settings.parallelToolCalls, forKey: .parallelToolCalls)
        // `json_object` requires the prompt to ask for JSON; structured
        // outputs need a supporting model. Both 400 otherwise, so the
        // settings validator drops degenerate schemas before we get here.
        if settings.responseFormat.isConfigured {
            try container.encode(settings.responseFormat, forKey: .responseFormat)
        }
        try container.encodeIfPresent(settings.serviceTier?.rawValue, forKey: .serviceTier)
        // Stable per-end-user ID for abuse isolation; hashed upstream.
        try container.encodeIfPresent(settings.endUserId, forKey: .user)
        try container.encodeIfPresent(settings.sessionId, forKey: .sessionId)
        if !settings.modalities.isEmpty {
            try container.encode(settings.modalities.map(\.rawValue), forKey: .modalities)
        }
        if settings.imageConfig.isConfigured {
            try container.encode(settings.imageConfig, forKey: .imageConfig)
        }

        if !settings.stop.isEmpty { try container.encode(settings.stop, forKey: .stop) }
        if !settings.logitBias.isEmpty { try container.encode(settings.logitBias, forKey: .logitBias) }
        if settings.logprobs {
            try container.encode(true, forKey: .logprobs)
            try container.encodeIfPresent(settings.topLogprobs, forKey: .topLogprobs)
        }
        if !settings.transforms.isEmpty { try container.encode(settings.transforms, forKey: .transforms) }
        if !settings.fallbackModels.isEmpty {
            // OpenRouter expects the primary model first in `models`.
            try container.encode([request.model] + settings.fallbackModels, forKey: .models)
        }

        if settings.reasoning.isConfigured {
            var reasoning = container.nestedContainer(keyedBy: ReasoningKeys.self, forKey: .reasoning)
            if let effort = settings.reasoning.effort {
                try reasoning.encode(effort.rawValue, forKey: .effort)
            } else if let budget = settings.reasoning.maxTokens {
                try reasoning.encode(budget, forKey: .maxTokens)
            } else if settings.reasoning.enabled {
                try reasoning.encode(true, forKey: .enabled)
            }
            if settings.reasoning.exclude { try reasoning.encode(true, forKey: .exclude) }
        }

        if settings.provider.isConfigured {
            var provider = container.nestedContainer(keyedBy: ProviderKeys.self, forKey: .provider)
            let routing = settings.provider
            if !routing.order.isEmpty { try provider.encode(routing.order, forKey: .order) }
            if !routing.only.isEmpty { try provider.encode(routing.only, forKey: .only) }
            if !routing.ignore.isEmpty { try provider.encode(routing.ignore, forKey: .ignore) }
            if routing.sort != .none { try provider.encode(routing.sort.rawValue, forKey: .sort) }
            if !routing.allowFallbacks { try provider.encode(false, forKey: .allowFallbacks) }
            if routing.requireParameters { try provider.encode(true, forKey: .requireParameters) }
            if routing.dataCollection != .allow {
                try provider.encode(routing.dataCollection.rawValue, forKey: .dataCollection)
            }
            if routing.zeroDataRetention { try provider.encode(true, forKey: .zdr) }
            var maxPrice: [String: Double] = [:]
            if let v = routing.maxPromptPrice { maxPrice["prompt"] = v }
            if let v = routing.maxCompletionPrice { maxPrice["completion"] = v }
            if let v = routing.maxImagePrice { maxPrice["image"] = v }
            if let v = routing.maxAudioPrice { maxPrice["audio"] = v }
            if let v = routing.maxRequestPrice { maxPrice["request"] = v }
            if !maxPrice.isEmpty {
                try provider.encode(MaxPriceCaps(caps: maxPrice), forKey: .maxPrice)
            }
        }

        var plugins: [AnyEncodablePlugin] = []
        if settings.webSearch {
            plugins.append(AnyEncodablePlugin(WebPlugin(maxResults: settings.webSearchMaxResults)))
        }
        for extra in settings.extraPlugins {
            plugins.append(AnyEncodablePlugin(extra))
        }
        if !plugins.isEmpty {
            try container.encode(plugins, forKey: .plugins)
        }
    }

    private enum ReasoningKeys: String, CodingKey {
        case effort, exclude, enabled
        case maxTokens = "max_tokens"
    }

    private enum ProviderKeys: String, CodingKey {
        case order, only, ignore, sort, zdr, maxPrice = "max_price"
        case allowFallbacks = "allow_fallbacks"
        case requireParameters = "require_parameters"
        case dataCollection = "data_collection"
    }

    private struct WebPlugin: Encodable {
        let id = "web"
        let maxResults: Int?
        enum CodingKeys: String, CodingKey {
            case id
            case maxResults = "max_results"
        }
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encodeIfPresent(maxResults, forKey: .maxResults)
        }
    }

    /// Type-erased plugin so the heterogeneous `[WebPlugin] + [ExtraPlugin]`
    /// list encodes as one `plugins` array.
    private struct AnyEncodablePlugin: Encodable {
        let encodeBody: (Encoder) throws -> Void
        init<P: Encodable>(_ plugin: P) {
            encodeBody = { try plugin.encode(to: $0) }
        }
        func encode(to encoder: Encoder) throws { try encodeBody(encoder) }
    }

    /// `provider.max_price` caps: USD per 1M tokens (prompt/completion),
    /// per image, per audio unit, or per request.
    private struct MaxPriceCaps: Encodable {
        let caps: [String: Double]
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: DynamicKey.self)
            for (key, value) in caps {
                try container.encode(value, forKey: DynamicKey(stringValue: key)!)
            }
        }
        private struct DynamicKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
    }
}

private struct StreamOptions: Encodable {
    let includeUsage: Bool
    enum CodingKeys: String, CodingKey { case includeUsage = "include_usage" }
}

/// Opts the request into OpenRouter's usage/cost accounting.
private struct UsageAccounting: Encodable { let include: Bool }

private struct ErrorEnvelope: Decodable {
    struct Body: Decodable { let message: String }
    let error: Body
}

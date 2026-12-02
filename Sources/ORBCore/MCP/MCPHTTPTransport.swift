import Foundation
import Synchronization

/// One HTTP exchange: the response head, then body chunks as they arrive.
struct MCPHTTPResponse: Sendable {
    let head: HTTPURLResponse
    let body: AsyncThrowingStream<Data, Error>

    var status: Int { head.statusCode }
    func header(_ name: String) -> String? { head.value(forHTTPHeaderField: name) }
}

/// URLSession plumbing for ONE remote MCP server.
///
/// Like `URLSessionStreamingTransport`, it yields each network chunk the
/// moment `didReceive data:` fires (never `URLSession.bytes`, which awaits per
/// byte), so an SSE reply is handled as soon as its event is complete. Unlike
/// it, a session belongs to one connection and is invalidated when that
/// connection closes (a URLSession retains its delegate until then), and
/// redirects are refused: the bearer token is meant for the configured URL
/// only, so a 3xx is reported to the user instead of being followed.
final class MCPHTTPTransport: NSObject, URLSessionDataDelegate, Sendable {
    private struct Exchange {
        let task: URLSessionDataTask
        var head: CheckedContinuation<HTTPURLResponse, Error>?
        let body: AsyncThrowingStream<Data, Error>.Continuation
    }

    private struct State {
        var session: URLSession?
        var exchanges: [Int: Exchange] = [:]
        var isClosed = false
    }

    private let state = Mutex(State())

    func send(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let task: URLSessionDataTask = try state.withLock { state in
            guard !state.isClosed else { throw MCPError.notConnected }
            let session = state.session ?? URLSession(configuration: Self.configuration, delegate: self, delegateQueue: nil)
            state.session = session
            return session.dataTask(with: request)
        }
        let id = task.taskIdentifier
        let (body, sink) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .unbounded)
        // A consumer that stops reading (reply found, caller cancelled)
        // cancels the request rather than draining the rest.
        sink.onTermination = { [weak self] _ in self?.cancel(id, with: CancellationError()) }
        state.withLock { $0.exchanges[id] = Exchange(task: task, head: nil, body: sink) }

        let head = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPURLResponse, Error>) in
                let registered = state.withLock { state -> Bool in
                    guard state.exchanges[id] != nil else { return false }
                    state.exchanges[id]?.head = continuation
                    return true
                }
                guard registered else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if Task.isCancelled { cancel(id, with: CancellationError()) } else { task.resume() }
            }
        } onCancel: {
            self.cancel(id, with: CancellationError())
        }
        return MCPHTTPResponse(head: head, body: body)
    }

    /// Fails every exchange in flight; the session stays usable.
    func cancelAll(with error: Error) {
        let exchanges = state.withLock { state in
            defer { state.exchanges.removeAll() }
            return Array(state.exchanges.values)
        }
        for exchange in exchanges { Self.fail(exchange, with: error) }
    }

    /// Fails everything in flight and releases the session for good.
    func close() {
        let (session, exchanges) = state.withLock { state in
            defer {
                state.isClosed = true
                state.session = nil
                state.exchanges.removeAll()
            }
            return (state.session, Array(state.exchanges.values))
        }
        for exchange in exchanges { Self.fail(exchange, with: MCPError.notConnected) }
        session?.invalidateAndCancel()
    }

    private func cancel(_ id: Int, with error: Error) {
        guard let exchange = state.withLock({ $0.exchanges.removeValue(forKey: id) }) else { return }
        Self.fail(exchange, with: error)
    }

    private static func fail(_ exchange: Exchange, with error: Error) {
        exchange.task.cancel()
        exchange.head?.resume(throwing: error)
        exchange.body.finish(throwing: error)
    }

    private static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        // Per-request deadlines are enforced by the connection; this only
        // keeps URLSession from giving up on a quiet SSE stream first.
        configuration.timeoutIntervalForResource = 3_600
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return configuration
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let head = state.withLock { state -> CheckedContinuation<HTTPURLResponse, Error>? in
            defer { state.exchanges[dataTask.taskIdentifier]?.head = nil }
            return state.exchanges[dataTask.taskIdentifier]?.head
        }
        if let http = response as? HTTPURLResponse {
            head?.resume(returning: http)
        } else {
            head?.resume(throwing: MCPError.transport("the server returned a non-HTTP response"))
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        state.withLock { $0.exchanges[dataTask.taskIdentifier]?.body }?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let exchange = state.withLock({ $0.exchanges.removeValue(forKey: task.taskIdentifier) }) else { return }
        let failure: Error? = error.map { error in
            (error as? URLError)?.code == .cancelled
                ? CancellationError() as Error
                : MCPError.transport(error.localizedDescription)
        }
        exchange.head?.resume(throwing: failure ?? MCPError.transport("the server sent no response"))
        if let failure { exchange.body.finish(throwing: failure) } else { exchange.body.finish() }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Incremental `text/event-stream` parser: returns each complete event's
/// `data` (multi-line data joined by "\n"). `event`, `id` and `retry` fields
/// and comment lines are ignored; MCP carries one JSON-RPC message per event.
struct MCPSSEParser {
    let limit: Int
    private var line = Data()
    private var data = Data()
    private var hasData = false
    private var afterCR = false

    init(limit: Int) { self.limit = limit }

    mutating func consume(_ chunk: Data) throws -> [Data] {
        var events: [Data] = []
        for byte in chunk {
            if afterCR {
                afterCR = false
                if byte == 0x0A { continue }  // CRLF is one line break.
            }
            switch byte {
            case 0x0D:
                afterCR = true
                if let event = endLine() { events.append(event) }
            case 0x0A:
                if let event = endLine() { events.append(event) }
            default:
                line.append(byte)
                guard line.count + data.count <= limit else {
                    throw MCPError.transport("a server event exceeded \(limit) bytes")
                }
            }
        }
        return events
    }

    /// End of stream: a final event missing its blank line is still delivered.
    mutating func finish() -> [Data] {
        var events: [Data] = []
        if !line.isEmpty, let event = endLine() { events.append(event) }
        if let event = endLine() { events.append(event) }
        return events
    }

    private mutating func endLine() -> Data? {
        defer { line.removeAll(keepingCapacity: true) }
        guard !line.isEmpty else {
            // A blank line dispatches the event.
            guard hasData else { return nil }
            defer { data = Data(); hasData = false }
            return data
        }
        guard line.first != 0x3A else { return nil }  // ":" comment
        let colon = line.firstIndex(of: 0x3A)
        let field = colon.map { line[line.startIndex..<$0] } ?? line[...]
        guard field.elementsEqual("data".utf8) else { return nil }
        var value = colon.map { line[line.index(after: $0)...] } ?? Data()[...]
        if value.first == 0x20 { value = value.dropFirst() }
        if hasData { data.append(0x0A) }
        data.append(contentsOf: value)
        hasData = true
        return nil
    }
}

import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// Exercises the real `URLSessionStreamingTransport` against a genuine local
/// HTTP server that emits SSE chunks with deliberate pauses between them.
///
/// The bug this guards against: an implementation that buffers the response
/// body (or iterates it byte-by-byte through a fixed-size block) does not
/// surface a chunk until the buffer fills or the body ends. That makes
/// time-to-first-token track the whole response instead of the first chunk —
/// exactly the "not snappy" symptom. Asserting on *ordering*, not just final
/// content, is what catches it.
///
/// The delivery tests are causal rather than wall-clock: in lockstep mode the
/// server does not send chunk N+1 (or close the body) until the test's reader
/// has actually received chunk N. A non-buffering transport always satisfies
/// that, however slowly a loaded host schedules the reader; a buffering
/// transport never can, because it withholds chunk N until more bytes or EOF
/// arrive — so the server's wait times out and the test fails. Comparing
/// arrival timestamps instead flaked under the full parallel suite (a starved
/// reader sees on-time chunks late, which looks exactly like buffering).
@Suite(.serialized)
struct StreamingTransportLatencyTests {

    /// How long the lockstep server waits for the reader to acknowledge a
    /// chunk. Generous on purpose: it only bounds how long a *broken*
    /// (buffering) transport takes to fail; a correct one never waits on it.
    private static let lockstepTimeout: TimeInterval = 10

    /// Shared between the reader (records what it received) and the server
    /// thread (blocks until a given chunk has reached the reader).
    private final class LatencyLockstepGate: @unchecked Sendable {
        private let condition = NSCondition()
        private var received = ""

        func record(_ text: String) {
            condition.lock()
            received += text
            condition.broadcast()
            condition.unlock()
        }

        /// Blocks the calling (server) thread until the reader has received
        /// `marker`, or until `timeout`. Returns whether it was received.
        func waitUntilReceived(_ marker: String, timeout: TimeInterval) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            let deadline = Date(timeIntervalSinceNow: timeout)
            while !received.contains(marker) {
                if !condition.wait(until: deadline) { return received.contains(marker) }
            }
            return true
        }
    }

    /// Minimal single-connection HTTP server that writes pre-scripted chunks
    /// with a delay between each — or, with a `lockstep` gate, only after the
    /// reader has received the previous chunk — then closes.
    private final class ChunkedServer: @unchecked Sendable {
        private let listener: FileHandle
        private var socket: Int32 = -1
        let port: UInt16
        private let ackLock = NSLock()
        private var acks: [Bool] = []

        /// One entry per lockstep wait, in chunk order: whether the reader had
        /// received that chunk before the server sent anything after it.
        var acknowledgements: [Bool] {
            ackLock.lock()
            defer { ackLock.unlock() }
            return acks
        }

        init(
            chunks: [String],
            gap: TimeInterval,
            headerDelay: TimeInterval = 0,
            lockstep gate: LatencyLockstepGate? = nil
        ) throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0 // let the kernel choose a free port
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")

            let bindResult = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0, Darwin.listen(fd, 1) == 0 else {
                close(fd)
                throw NSError(domain: "ChunkedServer", code: 1)
            }

            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &len)
                }
            }
            port = UInt16(bigEndian: bound.sin_port)
            socket = fd
            listener = FileHandle(fileDescriptor: fd, closeOnDealloc: false)

            let listenFD = fd
            let ackTimeout = StreamingTransportLatencyTests.lockstepTimeout
            Thread.detachNewThread { [self] in
                var clientAddr = sockaddr()
                var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
                let client = Darwin.accept(listenFD, &clientAddr, &clientLen)
                guard client >= 0 else { return }
                var noSignal: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
                defer { close(client) }

                // Drain the request line/headers so the client can proceed.
                var scratch = [UInt8](repeating: 0, count: 4096)
                _ = Darwin.recv(client, &scratch, scratch.count, 0)
                if headerDelay > 0 { Thread.sleep(forTimeInterval: headerDelay) }

                let header = """
                    HTTP/1.1 200 OK\r
                    Content-Type: text/event-stream\r
                    Cache-Control: no-cache\r
                    Transfer-Encoding: chunked\r
                    \r

                    """
                _ = header.withCString { Darwin.send(client, $0, strlen($0), 0) }

                var gaveUp = false
                for chunk in chunks {
                    // HTTP chunked framing: size in hex, CRLF, payload, CRLF.
                    let framed = String(format: "%lX\r\n%@\r\n", chunk.utf8.count, chunk)
                    _ = framed.withCString { Darwin.send(client, $0, strlen($0), 0) }
                    if let gate {
                        // Hold every later byte (and EOF) until the reader has
                        // this chunk. After one miss, stop waiting so a broken
                        // transport fails in one timeout, not one per chunk.
                        guard !gaveUp else { continue }
                        let received = gate.waitUntilReceived(chunk, timeout: ackTimeout)
                        recordAck(received)
                        gaveUp = !received
                    } else {
                        Thread.sleep(forTimeInterval: gap)
                    }
                }
                _ = "0\r\n\r\n".withCString { Darwin.send(client, $0, strlen($0), 0) }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }

        private func recordAck(_ received: Bool) {
            ackLock.lock()
            acks.append(received)
            ackLock.unlock()
        }

        func shutdown() {
            if socket >= 0 { close(socket) }
        }
    }

    private func makeRequest(port: UInt16) -> URLRequest {
        URLRequest(url: URL(string: "http://127.0.0.1:\(port)/stream")!)
    }

    @Test("each SSE chunk is delivered as it arrives, not buffered to the end")
    func chunksArriveIncrementally() async throws {
        let chunks = (0..<4).map { "data: {\"n\":\($0)}\n\n" }
        let gate = LatencyLockstepGate()
        let server = try ChunkedServer(chunks: chunks, gap: 0, lockstep: gate)
        defer { server.shutdown() }

        let transport = URLSessionStreamingTransport()
        let stream = try await transport.bytes(for: makeRequest(port: server.port)).body

        var deliveries = 0
        var received = ""
        for try await data in stream {
            guard !data.isEmpty else { continue }
            deliveries += 1
            let text = String(decoding: data, as: UTF8.self)
            received += text
            gate.record(text)
        }

        // All payload must survive intact.
        for i in 0..<4 {
            #expect(received.contains("{\"n\":\(i)}"))
        }

        // The decisive assertion: every chunk reached the reader while the
        // server was still holding back everything after it (the next chunk,
        // or EOF for the last one). A buffering transport withholds chunk 0
        // until more bytes or EOF arrive, so the very first wait times out.
        #expect(
            server.acknowledgements == [true, true, true, true],
            "chunks not delivered before the server sent more: \(server.acknowledgements) — transport is buffering")
        #expect(
            deliveries >= 4,
            "expected one delivery per lockstep chunk, got \(deliveries)")
    }

    @Test("a chunk far smaller than any internal buffer is still delivered promptly")
    func smallChunkIsNotWithheld() async throws {
        // A single tiny chunk, then the server holds the body open until the
        // reader has it. An implementation that waits for a 4KB block to fill
        // (or for the body to close) can never deliver it in that window.
        let chunk = "data: hi\n\n"
        let gate = LatencyLockstepGate()
        let server = try ChunkedServer(chunks: [chunk], gap: 0, lockstep: gate)
        defer { server.shutdown() }

        let transport = URLSessionStreamingTransport()
        let stream = try await transport.bytes(for: makeRequest(port: server.port)).body

        var received = ""
        for try await data in stream where !data.isEmpty {
            let text = String(decoding: data, as: UTF8.self)
            received += text
            gate.record(text)
        }

        #expect(received == chunk)
        #expect(
            server.acknowledgements == [true],
            "tiny chunk was withheld until the body closed — transport is buffering")
    }

    @Test("cancelling a body reader releases it before the next network chunk")
    func cancelWhileWaitingForBody() async throws {
        let server = try ChunkedServer(chunks: ["first", "second"], gap: 0.8)
        defer { server.shutdown() }
        let body = try await URLSessionStreamingTransport().bytes(for: makeRequest(port: server.port)).body
        let (firstChunk, signal) = AsyncStream<Void>.makeStream()
        let reader = Task {
            do {
                for try await _ in body { signal.yield(()) }
                return true
            } catch is CancellationError { return true } catch { return false }
        }
        var iterator = firstChunk.makeAsyncIterator()
        _ = await iterator.next()
        let cancelledAt = ContinuousClock.now
        reader.cancel()
        let stopped = await reader.value
        #expect(stopped)
        #expect(cancelledAt.duration(to: .now) < .milliseconds(300))
        signal.finish()
    }

    @Test("cancelling before headers promptly releases the caller")
    func cancelWhileAwaitingHeaders() async throws {
        let server = try ChunkedServer(chunks: ["data: [DONE]\n\n"], gap: 0, headerDelay: 0.8)
        defer { server.shutdown() }
        let transport = URLSessionStreamingTransport()
        let request = makeRequest(port: server.port)
        let start = ContinuousClock.now
        let waiting = Task {
            do {
                _ = try await transport.bytes(for: request)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        let wasCancelled = await waiting.value
        #expect(wasCancelled)
        #expect(start.duration(to: .now) < .milliseconds(350), "Stop must not wait for response headers")
    }

    @Test("HTTP status and headers are surfaced before the body streams")
    func responseMetadataIsAvailableUpFront() async throws {
        let server = try ChunkedServer(chunks: ["data: x\n\n"], gap: 0.05)
        defer { server.shutdown() }

        let transport = URLSessionStreamingTransport()
        let result = try await transport.bytes(for: makeRequest(port: server.port))
        let stream = result.body

        let http = try #require(result.response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        // Status must be known before draining, so error responses can be
        // detected without consuming the whole body.
        #expect(
            (http.value(forHTTPHeaderField: "Content-Type") ?? "")
                .contains("text/event-stream")
        )

        for try await _ in stream {}
    }
}

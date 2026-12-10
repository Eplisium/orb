import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// Transport double that records which thread each request body was built on
/// and serves one scripted JSON answer per `send`. No network, no Keychain.
final class MediaFixBodyProbeTransport: MediaTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var builtOnMain: [Bool] = []
    private var recorded: [URLRequest] = []
    private var answers: [String]
    let keyLookups = MockCallCounter()

    init(answers: [String]) {
        self.answers = answers
        let counter = keyLookups
        super.init(
            session: URLSession(configuration: .ephemeral),
            apiKeyProvider: {
                counter.increment()
                return "test-key"
            })
    }

    /// One entry per body built through the transport: true when the builder
    /// ran on the main thread.
    var buildsOnMain: [Bool] { lock.withLock { builtOnMain } }
    var sent: [URLRequest] { lock.withLock { recorded } }

    override func buildBody(_ build: @Sendable () throws -> Data) async throws -> Data {
        try await super.buildBody {
            let onMain = Thread.isMainThread
            lock.withLock { builtOnMain.append(onMain) }
            return try build()
        }
    }

    override func send<T: Decodable>(_ request: URLRequest, as type: T.Type) async throws -> T {
        let answer = lock.withLock { () -> String in
            recorded.append(request)
            return answers.isEmpty ? "{}" : answers.removeFirst()
        }
        return try JSONDecoder().decode(T.self, from: Data(answer.utf8))
    }
}

@Suite("MediaFix: request bodies are built off the main actor")
@MainActor
struct MediaFixBodyEncodingTests {
    private func jsonObject(_ data: Data?) throws -> NSDictionary {
        let bytes = try #require(data)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? NSDictionary)
    }

    @Test("image generation encodes its body off the main thread, unchanged")
    func imageBody() async throws {
        let transport = MediaFixBodyProbeTransport(answers: [#"{"data":[]}"#])
        var request = ImageGenRequest(model: "image/model", prompt: "draw")
        request.inputReferences = ["data:image/png;base64,AAAA/BBB+", "https://example.com/ref.png"]
        _ = try await ImageGenService(transport: transport).generateWithUsage(request)

        #expect(transport.buildsOnMain == [false])
        let sent = try #require(transport.sent.first)
        #expect(sent.httpMethod == "POST")
        #expect(sent.url?.path == "/api/v1/images")
        #expect(try jsonObject(sent.httpBody) == jsonObject(JSONEncoder().encode(request)))
    }

    @Test("invalid image options are refused before any body is built or key read")
    func imageValidationOrder() async throws {
        let transport = MediaFixBodyProbeTransport(answers: [])
        var request = ImageGenRequest(model: "m", prompt: "x")
        request.n = 11
        await #expect(throws: MediaServiceError.self) {
            try await ImageGenService(transport: transport).generateWithUsage(request)
        }
        #expect(transport.buildsOnMain.isEmpty)
        #expect(transport.keyLookups.current == 0)
        #expect(transport.sent.isEmpty)
    }

    @Test("video submission encodes its body off the main thread, unchanged")
    func videoBody() async throws {
        let transport = MediaFixBodyProbeTransport(answers: [#"{"id":"mediafix-job","status":"completed"}"#])
        let service = VideoGenService(transport: transport, jobController: JobController(database: DatabaseManager()))
        var request = VideoGenRequest(model: "video/mediafix-\(UUID().uuidString)", prompt: "pan")
        request.firstFrameImage = "data:image/png;base64,AAAA/BBB+"
        _ = try await service.submitAndPoll(request, pollInterval: .milliseconds(1))

        #expect(transport.buildsOnMain == [false])
        let sent = try #require(transport.sent.first)
        #expect(sent.httpMethod == "POST")
        #expect(sent.url?.path == "/api/v1/videos")
        #expect(try jsonObject(sent.httpBody) == jsonObject(JSONEncoder().encode(request)))
    }

    @Test("multipart transcription assembles its body off the main thread, byte for byte")
    func transcriptionMultipartBody() async throws {
        let transport = MediaFixBodyProbeTransport(answers: [#"{"text":"hi"}"#])
        var request = TranscriptionRequest(model: "stt/m", filename: "a.wav", mimeType: "audio/wav", audioData: Data([1, 2, 3]))
        request.language = "en"
        _ = try await SpeechService(transport: transport).transcribe(request)

        #expect(transport.buildsOnMain == [false])
        let sent = try #require(transport.sent.first)
        let contentType = try #require(sent.value(forHTTPHeaderField: "Content-Type"))
        let prefix = "multipart/form-data; boundary="
        #expect(contentType.hasPrefix(prefix))
        #expect(sent.httpBody == request.multipartBody(boundary: String(contentType.dropFirst(prefix.count))))
    }

    @Test("large transcription builds its base64 JSON body off the main thread")
    func transcriptionJSONBody() async throws {
        let transport = MediaFixBodyProbeTransport(answers: [#"{"text":"hi"}"#])
        // One byte over the multipart limit selects the JSON input_audio form.
        let audio = Data(count: 25_000_001)
        #expect(TranscriptionRequest.usesJSONInputAudio(byteCount: audio.count))
        let request = TranscriptionRequest(model: "stt/m", filename: "long.mp3", mimeType: "audio/mpeg", audioData: audio)
        _ = try await SpeechService(transport: transport).transcribe(request)

        #expect(transport.buildsOnMain == [false])
        let sent = try #require(transport.sent.first)
        #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try jsonObject(sent.httpBody)
        let input = try #require(body["input_audio"] as? [String: String])
        #expect(input["format"] == "mp3")
        #expect(input["data"] == audio.base64EncodedString())
    }

    @Test("a JSON transcription with no usable extension fails before the key is read")
    func transcriptionJSONValidationOrder() async throws {
        let transport = MediaFixBodyProbeTransport(answers: [])
        let request = TranscriptionRequest(
            model: "stt/m", filename: "no-extension", mimeType: "audio/mpeg", audioData: Data(count: 25_000_001))
        await #expect(throws: MediaServiceError.self) {
            try await SpeechService(transport: transport).transcribe(request)
        }
        #expect(transport.keyLookups.current == 0)
        #expect(transport.sent.isEmpty)
    }

    @Test("file upload assembles its multipart body off the main thread, byte for byte")
    func uploadBody() async throws {
        let transport = MediaFixBodyProbeTransport(answers: [#"{"id":"or_file_1"}"#])
        let payload = Data([0, 255, 13, 10, 45, 45])
        let file = try await FileService(transport: transport).upload(filename: "a\"b.bin", mimeType: "application/octet-stream", data: payload)

        #expect(file.id == "or_file_1")
        #expect(transport.buildsOnMain == [false])
        let sent = try #require(transport.sent.first)
        let contentType = try #require(sent.value(forHTTPHeaderField: "Content-Type"))
        let prefix = "multipart/form-data; boundary="
        #expect(contentType.hasPrefix(prefix))
        let boundary = String(contentType.dropFirst(prefix.count))
        var expected = Data()
        expected.append(Data("--\(boundary)\r\n".utf8))
        expected.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"a_b.bin\"\r\n".utf8))
        expected.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        expected.append(payload)
        expected.append(Data("\r\n--\(boundary)--\r\n".utf8))
        #expect(sent.httpBody == expected)
    }

    @Test("an empty upload is refused before any body is built or key read")
    func uploadValidationOrder() async throws {
        let transport = MediaFixBodyProbeTransport(answers: [])
        await #expect(throws: MediaServiceError.self) {
            try await FileService(transport: transport).upload(filename: "empty.bin", mimeType: "application/octet-stream", data: Data())
        }
        #expect(transport.buildsOnMain.isEmpty)
        #expect(transport.keyLookups.current == 0)
    }

    @Test("LocalFileRead returns the bytes it read, not a lazy file mapping")
    func localFileReadIsEager() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("orb-mediafix-read-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        let count = 4 * 1024 * 1024
        try Data(repeating: 0xAA, count: count).write(to: url)

        let read = try await LocalFileRead.data(at: url)

        // Rewrite the same file in place. A memory-mapped Data would show the
        // new bytes when first touched; bytes read up front cannot change.
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(repeating: 0xBB, count: count))
        try handle.synchronize()
        try handle.close()

        #expect(read.count == count)
        #expect(read == Data(repeating: 0xAA, count: count))
    }
}

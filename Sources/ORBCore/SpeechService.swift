import Foundation
import Observation

// MARK: - Speech: TTS (`POST /audio/speech`) + STT (`POST /audio/transcriptions`)

package struct SpeechRequest: Encodable {
    package var model: String
    package var input: String
    package var voice: String?
    package var responseFormat: String? = nil
    package var speed: Double? = nil

    package init(
        model: String,
        input: String,
        voice: String? = nil,
        responseFormat: String? = nil,
        speed: Double? = nil
    ) {
        self.model = model
        self.input = input
        self.voice = voice
        self.responseFormat = responseFormat
        self.speed = speed
    }

    enum CodingKeys: String, CodingKey {
        case model, input, voice, speed
        case responseFormat = "response_format"
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(input, forKey: .input)
        try container.encodeIfPresent(voice, forKey: .voice)
        try container.encodeIfPresent(responseFormat, forKey: .responseFormat)
        try container.encodeIfPresent(speed, forKey: .speed)
    }
}

package struct TranscriptionRequest: Encodable, Sendable {
    package var model: String
    var filename: String
    var mimeType: String
    var audioData: Data
    package var language: String? = nil
    package var responseFormat: String? = nil
    var temperature: Double? = nil
    package var timestampGranularities: [String]? = nil

    package init(
        model: String,
        filename: String,
        mimeType: String,
        audioData: Data,
        language: String? = nil,
        responseFormat: String? = nil,
        temperature: Double? = nil,
        timestampGranularities: [String]? = nil
    ) {
        self.model = model
        self.filename = filename
        self.mimeType = mimeType
        self.audioData = audioData
        self.language = language
        self.responseFormat = responseFormat
        self.temperature = temperature
        self.timestampGranularities = timestampGranularities
    }

    /// Whether the response carries timestamps, segments and usage worth
    /// keeping as JSON. Decided by the format this request asks for, never
    /// by a picker that can change while the request is in flight.
    package var wantsStructuredTranscript: Bool { responseFormat == "verbose_json" }

    /// Multipart is limited to 25 MB; the documented JSON input_audio form
    /// accepts larger files. Keep threshold independently testable without
    /// allocating a giant fixture.
    static func usesJSONInputAudio(byteCount: Int) -> Bool { byteCount > 25_000_000 }

    /// STTRequest JSON: raw base64 bytes, never a data URI.
    func jsonBody() throws -> Data {
        struct InputAudio: Encodable { let data: String; let format: String }
        struct Body: Encodable {
            let model: String
            let inputAudio: InputAudio
            let language: String?
            let responseFormat: String?
            let temperature: Double?
            let timestampGranularities: [String]?
            enum CodingKeys: String, CodingKey {
                case model, language, temperature
                case inputAudio = "input_audio"
                case responseFormat = "response_format"
                case timestampGranularities = "timestamp_granularities"
            }
        }
        let format = (filename as NSString).pathExtension.lowercased()
        guard !format.isEmpty, format.range(of: "^[a-zA-Z0-9][a-zA-Z0-9+._-]{0,15}$", options: .regularExpression) != nil else {
            throw MediaServiceError.invalidUpload("JSON transcription requires a supported audio filename extension (format).")
        }
        return try JSONEncoder().encode(
            Body(
                model: model,
                inputAudio: InputAudio(data: audioData.base64EncodedString(), format: format),
                language: language, responseFormat: responseFormat,
                temperature: temperature, timestampGranularities: timestampGranularities))
    }

    /// Multipart body. OpenRouter also accepts a JSON `input_audio` form,
    /// but multipart avoids an extra ~33% base64 overhead on device.
    /// Files above 25 MB use the documented JSON input_audio form instead.
    func multipartBody(boundary: String) -> Data {
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        func field(_ name: String, _ value: String) {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append("\(value)\r\n")
        }
        field("model", model)
        if let language { field("language", language) }
        if let responseFormat { field("response_format", responseFormat) }
        if let temperature { field("temperature", String(temperature)) }
        for granularity in timestampGranularities ?? [] { field("timestamp_granularities[]", granularity) }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"\(FileService.safeMultipartFilename(filename))\"\r\n")
        append("Content-Type: \(mimeType)\r\n\r\n")
        body.append(audioData)
        append("\r\n--\(boundary)--\r\n")
        return body
    }
}

package struct TranscriptionResponse: Decodable {
    package let text: String
    package let language: String?
    package let duration: Double?
    package let task: String?
    package let confidence: Double?
    package let usage: Usage?
    package let segments: [Segment]?
    package let words: [Word]?

    package struct Usage: Decodable {
        package let cost: Double?
        package let inputTokens: Int?
        package let outputTokens: Int?
        package let totalTokens: Int?
        package let seconds: Double?
        enum CodingKeys: String, CodingKey {
            case cost, seconds
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case totalTokens = "total_tokens"
        }
    }
    package struct Segment: Decodable {
        package let id: Int
        package let start: Double
        package let end: Double
        package let text: String
        package let speaker: Int?
        let seek: Int?
        package let tokens: [Int]?
        let temperature: Double?
        let avgLogprob: Double?
        let compressionRatio: Double?
        let noSpeechProb: Double?
        enum CodingKeys: String, CodingKey {
            case id, start, end, text, speaker, seek, tokens, temperature
            case avgLogprob = "avg_logprob"
            case compressionRatio = "compression_ratio"
            case noSpeechProb = "no_speech_prob"
        }
    }
    package struct Word: Decodable {
        package let word: String
        package let start: Double
        package let end: Double
        package let confidence: Double?
        package let speaker: Int?
    }

    enum CodingKeys: String, CodingKey { case text, language, duration, task, confidence, usage, segments, words }
}

@MainActor
@Observable
package final class SpeechService {
    package var isWorking = false
    var lastError: String?

    private let transport: MediaTransport

    package init(transport: MediaTransport = MediaTransport()) { self.transport = transport }

    /// Synthesizes speech; returns raw audio bytes plus the MIME type.
    package func synthesize(_ request: SpeechRequest) async throws -> (Data, String?) {
        isWorking = true
        defer { isWorking = false }
        let body = try JSONEncoder().encode(request)
        let urlRequest = try transport.request(path: "audio/speech", method: "POST", body: body)
        let output = try await transport.sendRaw(urlRequest)
        // Raw audio bodies carry no usage block, so spend is unknown here.
        UsageLedger.shared.record(.speech, model: request.model, cost: nil)
        return output
    }

    /// Transcribes audio bytes to text via multipart upload.
    /// Multipart through 25 MB, documented base64 JSON for larger files.
    package func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResponse {
        guard request.timestampGranularities?.allSatisfy({ ["word", "segment"].contains($0) }) ?? true else {
            throw MediaServiceError.invalidUpload("Timestamp granularity must be word or segment.")
        }
        guard request.audioData.count <= LocalFilePreflight.maxTranscriptionBytes else {
            throw MediaServiceError.invalidUpload("\"\(request.filename)\" exceeds the 100 MB transcription limit.")
        }
        isWorking = true
        defer { isWorking = false }
        if TranscriptionRequest.usesJSONInputAudio(byteCount: request.audioData.count) {
            // Up to 100 MB of audio becomes base64 JSON: build it off the main actor.
            let body = try await transport.buildBody { try request.jsonBody() }
            let large: TranscriptionResponse = try await transport.send(transport.request(path: "audio/transcriptions", method: "POST", body: body))
            recordTranscription(large, model: request.model)
            return large
        }
        let boundary = "ORB-\(UUID().uuidString)"
        var urlRequest = try transport.request(path: "audio/transcriptions", method: "POST")
        urlRequest.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try await transport.buildBody { request.multipartBody(boundary: boundary) }
        let response: TranscriptionResponse = try await transport.send(urlRequest)
        recordTranscription(response, model: request.model)
        return response
    }

    private func recordTranscription(_ response: TranscriptionResponse, model: String) {
        UsageLedger.shared.record(
            .transcription, model: model, cost: response.usage?.cost,
            promptTokens: response.usage?.inputTokens,
            completionTokens: response.usage?.outputTokens,
            totalTokens: response.usage?.totalTokens)
    }
}

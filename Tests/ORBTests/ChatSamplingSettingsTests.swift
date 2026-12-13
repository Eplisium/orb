import Foundation
import SwiftUI
import Testing

@testable import ORB
@testable import ORBCore

@MainActor
@Suite("Chat sampling request settings")
struct ChatSamplingSettingsTests {
    // In-memory stand-ins for the existing AppStorage keys. No defaults, Keychain or network.
    private struct Preferences {
        var advanced = GenerationSettings.default
        var temperature = 1.25
        var modelDefault = false
        var maxTokens = 4096.0
    }

    private func controls() -> ChatSamplingSettings {
        var saved = Preferences()
        let values = Binding(get: { saved }, set: { saved = $0 })
        return ChatSamplingSettings(
            advanced: values.advanced, temperature: values.temperature,
            modelDefault: values.modelDefault, maxTokens: values.maxTokens)
    }

    private func body(_ controls: ChatSamplingSettings) throws -> [String: Any] {
        let request = OpenRouterRequest(
            apiKey: "", model: "test/model", messages: [.init(role: "user", content: "hi")],
            settings: controls.request.wrappedValue)
        let data = try OpenRouterRequestEncoder.encodeBody(request, stream: true)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("Advanced edits replace saved quick settings, including a cap above the quick slider range")
    func advancedEdits() throws {
        let controls = controls()
        let sheet = controls.request
        #expect(sheet.wrappedValue.temperature == 1.25)
        #expect(sheet.wrappedValue.maxTokens == 4096)
        sheet.wrappedValue.temperature = 0
        sheet.wrappedValue.maxTokens = 32_769
        sheet.wrappedValue.topP = 0.8
        #expect(controls.temperature == 0)
        #expect(controls.maxTokens == 32_769)
        let encoded = try body(controls)
        #expect(encoded["temperature"] as? Double == 0)
        #expect(encoded["max_tokens"] as? Int == 32_769)
        #expect(encoded["top_p"] as? Double == 0.8)
    }

    @Test("Provider defaults omit both fields; quick changes reach the sheet and the wire")
    func providerDefaults() throws {
        let controls = controls()
        let sheet = controls.request
        sheet.wrappedValue.temperature = nil
        sheet.wrappedValue.maxTokens = nil
        #expect(controls.modelDefault)
        #expect(controls.temperature == 1.25)
        #expect(controls.maxTokens == 0)
        let omitted = try body(controls)
        #expect(omitted["temperature"] == nil)
        #expect(omitted["max_tokens"] == nil)

        controls.quickTemperature.wrappedValue = 0.35
        controls.maxTokens = 1024
        #expect(sheet.wrappedValue.temperature == 0.35)
        #expect(sheet.wrappedValue.maxTokens == 1024)
        let encoded = try body(controls)
        #expect(encoded["temperature"] as? Double == 0.35)
        #expect(encoded["max_tokens"] as? Int == 1024)
    }

    @Test("Reset clears quick and advanced overrides and restores the default request")
    func reset() throws {
        let controls = controls()
        controls.modelDefault = true
        controls.request.wrappedValue.topK = 42
        controls.request.wrappedValue = .default
        #expect(controls.request.wrappedValue == GenerationSettings.default)
        #expect(!controls.modelDefault)
        #expect(controls.temperature == 0.7)
        #expect(controls.maxTokens == 0)
        let encoded = try body(controls)
        #expect(encoded["temperature"] as? Double == 0.7)
        #expect(encoded["max_tokens"] == nil)
        #expect(encoded["top_k"] == nil)
    }
}

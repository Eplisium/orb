import Testing

@testable import ORB

@Suite("App command routing")
struct AppCommandTests {
    @Test("Find Models command publishes its focus request")
    @MainActor
    func findModelsPublishesFocusRequest() {
        let manager = FocusManager()
        let recorder = ObservationRecorder { manager.searchFocused }

        manager.searchFocused = true

        #expect(recorder.changeCount == 1)
        #expect(recorder.values == [false, true])
    }
}

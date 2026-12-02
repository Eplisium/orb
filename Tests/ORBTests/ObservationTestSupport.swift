import Observation
import Testing

/// Test stand-in for the Combine publishers `@Published` used to provide
/// (`service.$conversations.sink { … }`, `objectWillChange.sink { … }`).
///
/// `withObservationTracking` fires once, synchronously, in the property's
/// `willSet`. The recorder re-arms right there, so it counts every mutation
/// of anything `read` touches — exactly what a sink on each of those
/// publishers counted — and never misses one between two changes. Because a
/// change is seen before it is stored, the value read on re-arming is the
/// state left by the *previous* change; `values` therefore lists the initial
/// value, the state after each change, and (read live) the current state.
@MainActor
final class ObservationRecorder<Value> {
    private let read: @MainActor () -> Value
    private let onState: (@MainActor (Value) -> Void)?
    private var settled: [Value] = []
    private var isActive = true

    /// Number of observed mutations since the recorder was created.
    private(set) var changeCount = 0

    /// - Parameters:
    ///   - read: the observable reads to track (and the value to record).
    ///   - onState: called with every state the recorder sees: the initial
    ///     one and the state between successive changes. Use it to catch
    ///     short-lived states that sampling with sleeps would miss.
    init(_ read: @escaping @MainActor () -> Value, onState: (@MainActor (Value) -> Void)? = nil) {
        self.read = read
        self.onState = onState
        arm()
    }

    /// Every distinct state observed so far, ending with the current one.
    var values: [Value] { settled + [read()] }

    /// Stops recording; later changes are ignored.
    func cancel() { isActive = false }

    private func arm(record: Bool = true) {
        let value = withObservationTracking {
            read()
        } onChange: { [weak self] in
            // Mutations of the observed models happen on the main actor.
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                self.changeCount += 1
                // Re-reading now sees the state left by the previous
                // change; for the first change that is the initial value,
                // which is already recorded.
                self.arm(record: self.changeCount > 1)
            }
        }
        guard record else { return }
        settled.append(value)
        onState?(value)
    }
}

/// Waits (bounded) until `condition` holds, yielding the main actor between
/// checks. Returns the final evaluation so callers can `#expect` it.
@MainActor
@discardableResult
func waitForObservation(
    timeout: Duration = .seconds(2),
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

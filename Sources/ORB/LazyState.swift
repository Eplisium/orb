import SwiftUI

/// `@StateObject`'s creation semantics for an `@Observable` model.
///
/// `@State private var model = Model()` evaluates `Model()` every time the
/// view struct is initialised and throws the extra instances away. That is
/// fine for cheap models, but several ORB models do real work in `init`
/// (Keychain presence checks, database loads, credential subscriptions).
/// `@LazyState` keeps `@StateObject`'s contract instead: the autoclosure runs
/// once per view identity, on first access, and the instance lives as long as
/// the view does. Observation tracking is unchanged — reading the model's
/// properties in `body` is what registers the dependency.
@MainActor
@propertyWrapper
struct LazyState<Model: AnyObject & Observable>: DynamicProperty {
    @MainActor
    private final class Holder {
        private var model: Model?
        private let make: () -> Model

        init(_ make: @escaping () -> Model) { self.make = make }

        var value: Model {
            if let model { return model }
            let created = make()
            model = created
            return created
        }
    }

    @State private var holder: Holder

    init(wrappedValue: @autoclosure @escaping () -> Model) {
        _holder = State(initialValue: Holder(wrappedValue))
    }

    var wrappedValue: Model { holder.value }

    /// `$model.property` bindings, as `@StateObject` offered.
    var projectedValue: Bindable<Model> { Bindable(holder.value) }
}

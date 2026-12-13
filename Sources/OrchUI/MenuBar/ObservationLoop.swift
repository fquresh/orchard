// One helper that re-reads an observable source each time the source changes.
import Observation

/// Reads a value from an observable source now, and again after each change of what `read` touched.
///
/// Only `read` is tracked. `apply` runs outside the tracking, so a write of the caller to its own
/// observable state never starts the loop again.
/// The change callback of `withObservationTracking` runs before the new value is set.
/// So the loop hops to the next main actor turn, and then reads. Changes in one turn give one read.
/// `cancel()` ends the loop. A loop that is cancelled never reads again.
@MainActor
final class ObservationLoop<Value> {
    private var isCancelled = false
    private let read: @MainActor () -> Value
    private let apply: @MainActor (Value) -> Void

    /// Starts the loop and reads once.
    init(read: @escaping @MainActor () -> Value, apply: @escaping @MainActor (Value) -> Void) {
        self.read = read
        self.apply = apply
        arm()
    }

    /// Ends the loop.
    func cancel() {
        isCancelled = true
    }

    private func arm() {
        guard !isCancelled else { return }
        let value = withObservationTracking {
            read()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.arm() }
        }
        apply(value)
    }
}

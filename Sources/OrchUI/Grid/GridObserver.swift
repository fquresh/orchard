// The observation of the store by the grid. It is like `ObservationLoop`, but it reads again in the blocks phase
// of the main run loop, before the update cycle of AppKit commits the change.
import CoreFoundation
import Observation

/// Reads a value from observable state now, and again after each change of what `read` touched.
///
/// Guarantees:
/// - `apply` runs once at the start, and once for each run loop turn in which the read state changed.
/// - The read after a change runs in the blocks phase of the main run loop: after the code that made the change,
///   and before the sources of that turn. So the grid scrolls in the same commit as the change of the cards.
///   Reason: with a `Task`, the update cycle committed the change first, and the scroll came 1 frame later.
/// - `apply` runs outside the tracking, so a write in `apply` does not start the loop again.
/// - After `cancel()`, the loop never reads again.
@MainActor
final class GridObserver<Value> {
    private var isCancelled = false
    private var isScheduled = false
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
            // The change callback runs before the new value is set, on the main thread for this state.
            MainActor.assumeIsolated { self?.schedule() }
        }
        apply(value)
    }

    private func schedule() {
        guard !isScheduled else { return }
        isScheduled = true
        let loop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isScheduled = false
                self.arm()
            }
        }
        CFRunLoopWakeUp(loop)
    }
}

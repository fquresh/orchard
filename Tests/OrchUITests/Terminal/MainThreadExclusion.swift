// A lock for tests that need the main thread for a long time, or that measure it.
// Swift Testing runs tests of different suites at the same time. A test that awaits gives the main actor to another
// test. A snapshot test holds the main thread for seconds (it runs the run loop by hand), and that distorts a test
// that measures the main thread. These tests take this lock, so they run one after the other.

/// A first-in first-out lock for async tests.
actor MainThreadExclusion {
    static let shared = MainThreadExclusion()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Runs `body` on the main actor while no other holder runs.
    @discardableResult
    func run<T: Sendable>(_ body: @MainActor () async -> T) async -> T {
        if locked {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            locked = true
        }
        let result = await body()
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
        return result
    }
}

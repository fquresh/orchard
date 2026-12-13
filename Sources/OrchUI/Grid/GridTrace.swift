// A hook that lets a measuring tool see the steps of the grid on its timeline.
import QuartzCore

/// The steps of the grid, for a measuring tool.
///
/// Guarantees: with no `sink` (the app), a step costs one load of a static and nothing else.
@MainActor
public enum GridTrace {
    /// Gets the name of each step and its duration in ms. The probe of `OrchProto` sets it.
    public static var sink: ((String, Double) -> Void)?

    /// Runs `body` and gives its name and duration to the sink.
    static func step<T>(_ name: String, _ body: () -> T) -> T {
        guard let sink else { return body() }
        let start = CACurrentMediaTime()
        let value = body()
        sink(name, (CACurrentMediaTime() - start) * 1000)
        return value
    }
}

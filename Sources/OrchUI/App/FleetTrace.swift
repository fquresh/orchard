// The trace of the view bodies and the user input.
// Each traced body emits one signpost event. A bench can also count the bodies in the process.
import Darwin
import os
import Synchronization

/// The signposts of the views and of the input: one `body` event for each run of a traced body,
/// and one `input` interval for each key action.
/// Read them with `log stream --level debug --signpost --predicate 'subsystem == "dev.orchard.app" AND category == "views"'`.
public enum FleetTrace {
    /// The signposter of the views.
    public nonisolated static let signposter = OSSignposter(subsystem: "dev.orchard.app", category: "views")

    /// The count of runs of each traced body, or `nil` while the count is off. A bench sets it to `[:]`.
    /// Reason: a bench in the same process reads the fan-out of one input without Instruments.
    public static var bodyCounts: [String: Int]?

    /// Notes one run of the body of a view. Call it as `let _ = FleetTrace.body("AgentCard")`.
    @inline(__always)
    public static func body(_ name: StaticString) {
        signposter.emitEvent("body", "\(name)")
        if bodyCounts != nil { bodyCounts?["\(name)", default: 0] += 1 }
    }

    /// The launch phases so far: each name with its time on the `CACurrentMediaTime` clock, in seconds.
    /// The probe reads them to split the launch time.
    public nonisolated static var launchMarks: [(name: String, seconds: Double)] {
        marks.withLock { $0 }
    }

    private nonisolated static let marks = Mutex<[(name: String, seconds: Double)]>([])

    /// The largest count of launch marks. Reason: only the launch path marks, and a bug must not grow the list.
    nonisolated static let maxMarks = 32

    /// Notes one launch phase, from any thread: a signpost event and a time in `launchMarks`.
    public nonisolated static func mark(_ name: StaticString) {
        signposter.emitEvent("launch", "\(name)")
        let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
        marks.withLock { list in
            if list.count < maxMarks { list.append(("\(name)", now)) }
        }
    }

    /// Runs one key action in a signpost interval.
    public static func input<T>(_ name: StaticString, _ action: () -> T) -> T {
        let interval = signposter.beginInterval("input", "\(name)")
        defer { signposter.endInterval("input", interval) }
        return action()
    }
}

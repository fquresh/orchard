/// A point on a monotonic clock, in milliseconds.
///
/// The origin has no meaning. Only the difference of two values has a meaning.
/// No type of `OrchCore` reads a clock. The owner of a state machine gives the value to each call.
/// A driver must take the value from a clock that runs during system sleep.
public struct Instant: Hashable, Comparable, Sendable, CustomStringConvertible {
    /// The milliseconds since the origin of the clock.
    public var milliseconds: Int64

    /// Creates a value from a millisecond count.
    public init(milliseconds: Int64) {
        self.milliseconds = milliseconds
    }

    /// The origin of the clock. Tests start here.
    public static let zero = Instant(milliseconds: 0)

    public static func < (lhs: Instant, rhs: Instant) -> Bool {
        lhs.milliseconds < rhs.milliseconds
    }

    /// Returns the instant that is `milliseconds` later. The sum saturates, it never traps.
    public static func + (lhs: Instant, milliseconds: Int64) -> Instant {
        let (sum, overflow) = lhs.milliseconds.addingReportingOverflow(milliseconds)
        if overflow { return Instant(milliseconds: milliseconds > 0 ? .max : .min) }
        return Instant(milliseconds: sum)
    }

    /// Returns the milliseconds from `rhs` to `lhs`. The difference saturates, it never traps.
    public static func - (lhs: Instant, rhs: Instant) -> Int64 {
        let (difference, overflow) = lhs.milliseconds.subtractingReportingOverflow(rhs.milliseconds)
        if overflow { return lhs.milliseconds > rhs.milliseconds ? .max : .min }
        return difference
    }

    public var description: String { "\(milliseconds) ms" }
}

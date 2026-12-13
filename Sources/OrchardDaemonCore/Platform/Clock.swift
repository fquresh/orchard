import OrchCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The time source of the daemon. Each part that needs a time takes it from here, so a test can replace it.
public protocol DaemonClock: Sendable {
    /// The wall time in milliseconds since the Unix epoch. Entity fields and file times use it.
    func wallMs() -> Int64
    /// A monotonic time that also runs during system sleep. Poll plans and hold timers use it.
    func now() -> Instant
}

/// The clock of the operating system.
public struct SystemClock: DaemonClock {
    /// Creates the clock.
    public init() {}

    public func wallMs() -> Int64 {
        Self.read(CLOCK_REALTIME)
    }

    public func now() -> Instant {
        #if canImport(Darwin)
        // On macOS, CLOCK_MONOTONIC continues to count while the system sleeps (man 3 clock_gettime).
        return Instant(milliseconds: Self.read(CLOCK_MONOTONIC))
        #else
        // On Linux, only CLOCK_BOOTTIME counts the time of a suspend.
        return Instant(milliseconds: Self.read(CLOCK_BOOTTIME))
        #endif
    }

    private static func read(_ id: clockid_t) -> Int64 {
        var time = timespec()
        // The call fails only for a bad clock id. The fallback 0 keeps the daemon alive.
        guard clock_gettime(id, &time) == 0 else { return 0 }
        return Int64(time.tv_sec) * 1_000 + Int64(time.tv_nsec) / 1_000_000
    }
}

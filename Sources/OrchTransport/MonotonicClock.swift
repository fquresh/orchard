import OrchCore

/// The real clock of the drivers, as `Instant` values for the state machines.
///
/// It is the continuous clock: it also counts the time while the machine sleeps.
/// After a wake, the dead time of the link is then over, and the session dials again.
struct MonotonicClock: Sendable {
    private let origin = ContinuousClock.now

    /// The time since the creation of this clock.
    var now: Instant {
        let elapsed = ContinuousClock.now - origin
        let parts = elapsed.components
        // 1 ms is 1,000,000,000,000,000 attoseconds.
        return Instant(milliseconds: parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
    }

    /// Waits until the clock shows `instant`. It throws when the task is cancelled.
    func sleep(until instant: Instant) async throws {
        try await ContinuousClock().sleep(until: origin.advanced(by: .milliseconds(instant.milliseconds)))
    }
}

/// Makes the random values that the drivers need, from the random source of the system.
enum SystemRandom {
    /// A random UUID of version 4 as text, for a command id.
    static func uuid() -> String {
        var generator = SystemRandomNumberGenerator()
        var bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        // Version 4 and the RFC 4122 variant.
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let digits = Array("0123456789abcdef".utf8)
        var text: [UInt8] = []
        for (index, byte) in bytes.enumerated() {
            if index == 4 || index == 6 || index == 8 || index == 10 { text.append(0x2D) }
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// A random seed for the backoff jitter of a session.
    static func seed() -> UInt64 {
        var generator = SystemRandomNumberGenerator()
        return generator.next()
    }
}

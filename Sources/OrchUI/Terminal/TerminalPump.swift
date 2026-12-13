// The pump moves output bytes from the stream into the terminal view in short slices.
// It keeps the main thread free: a flood of output never blocks one run loop turn for long.
import Dispatch

/// Feeds queued output bytes to a terminal in slices, and reports the bytes that the terminal took.
///
/// Guarantees:
/// - One slice feeds for `sliceBudgetNanos` at most, plus the time of its last call to the parser (about `targetFeedNanos`).
/// - Between two slices the run loop runs for at least `gapNanos`.
/// - Each byte that `enqueue` took is fed, or dropped by `clear`, and `consumed` reports it exactly one time.
///   So the credit window of the stream never leaks.
final class TerminalPump {
    /// The time that one slice may feed. Reason: a quarter of one 60 Hz frame (16.7 ms), so input and drawing keep their turn.
    static let sliceBudgetNanos: UInt64 = 4_000_000
    /// The largest size of one call to the terminal parser. Reason: at the measured 18 MB/s 16 KiB cost
    /// about 0.9 ms, so the budget check runs often enough to hold the slice near its budget.
    static let maxFeedBytes = 16_384
    /// The smallest size of one call to the terminal parser. Reason: below this size the call overhead dominates.
    static let minFeedBytes = 512
    /// The size of the first call, before the pump knows the speed of the parser.
    static let initialFeedBytes = 4_096
    /// The time that one call to the parser should take. Reason: one tenth of a frame; the size of the next call
    /// follows the measured speed, so a slow machine or a debug build still gets short calls.
    static let targetFeedNanos: UInt64 = 1_000_000
    /// The weight of the newest speed sample in the running estimate. Reason: one slow call (a preempted thread)
    /// must not collapse the size for long, and a real change of speed must show within a few calls.
    static let speedSampleWeight = 0.25
    /// The pause between two slices while bytes wait. Reason: SwiftTerm redraws at most each 16.7 ms and the main queue
    /// must serve events; 2 ms leaves the run loop free for about a third of the time at full flood.
    static let gapNanos: UInt64 = 2_000_000

    /// The counters of the pump. They never reach SwiftUI state.
    struct Stats: Equatable {
        /// The count of slices.
        var slices = 0
        /// The count of bytes that went into the terminal.
        var bytesFed = 0
        /// The longest slice, in nanoseconds.
        var maxSliceNanos: UInt64 = 0
        /// The longest single call to the terminal parser, in nanoseconds.
        var maxFeedNanos: UInt64 = 0
        /// The count of calls to the terminal parser.
        var feeds = 0
        /// The time of all calls to the terminal parser, in nanoseconds.
        var totalFeedNanos: UInt64 = 0
    }

    private var queue = TerminalByteQueue()
    private let feed: (ArraySlice<UInt8>) -> Void
    private let consumed: (Int) -> Void
    private let now: () -> UInt64
    private let schedule: (_ delayNanos: UInt64, _ work: @escaping @MainActor () -> Void) -> Void
    private var scheduled = false
    private var stopped = false
    /// The size of the next call to the parser.
    private var feedBytes = TerminalPump.initialFeedBytes
    /// The running estimate of the parser speed, in bytes for each nanosecond. `nil` before the first call.
    private var speed: Double?
    /// The statistics of this pump.
    private(set) var stats = Stats()

    /// The count of bytes that wait.
    var pendingBytes: Int { queue.count }

    /// Creates a pump.
    /// - Parameters:
    ///   - feed: gives bytes to the terminal. It runs on the main actor.
    ///   - consumed: receives the count of bytes that the terminal took, after each slice.
    ///   - now: a monotonic clock in nanoseconds.
    ///   - schedule: runs `work` on the main actor after `delayNanos`.
    init(
        feed: @escaping (ArraySlice<UInt8>) -> Void,
        consumed: @escaping (Int) -> Void,
        now: @escaping () -> UInt64 = TerminalPump.systemNow,
        schedule: @escaping (UInt64, @escaping @MainActor () -> Void) -> Void = TerminalPump.mainQueueSchedule
    ) {
        self.feed = feed
        self.consumed = consumed
        self.now = now
        self.schedule = schedule
    }

    /// The monotonic system clock in nanoseconds.
    nonisolated static func systemNow() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Runs `work` on the main queue after a delay. A delay of 0 runs it in the next turn of the main queue.
    nonisolated static func mainQueueSchedule(delayNanos: UInt64, work: @escaping @MainActor () -> Void) {
        let run: @Sendable () -> Void = { MainActor.assumeIsolated { work() } }
        if delayNanos == 0 {
            DispatchQueue.main.async(execute: run)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNanos)), execute: run)
        }
    }

    /// Adds bytes and starts a slice when none is due.
    func enqueue(_ bytes: [UInt8]) {
        guard !stopped, !bytes.isEmpty else { return }
        queue.append(bytes)
        scheduleSlice(after: 0)
    }

    /// Drops the bytes that wait, and reports them as consumed so that the credit returns.
    func clear() {
        let dropped = queue.removeAll()
        if dropped > 0 { consumed(dropped) }
    }

    /// Ends the pump. It drops the bytes that wait and reports them as consumed. Later calls do nothing.
    func stop() {
        guard !stopped else { return }
        clear()
        stopped = true
    }

    /// Runs one slice now. A test calls it. The pump calls it from `schedule`.
    func runSlice() {
        scheduled = false
        guard !stopped, !queue.isEmpty else { return }
        let start = now()
        var fed = 0
        while !queue.isEmpty {
            let piece = queue.take(limit: feedBytes)
            let before = now()
            feed(piece)
            let after = now()
            stats.maxFeedNanos = max(stats.maxFeedNanos, after &- before)
            stats.feeds += 1
            stats.totalFeedNanos += after &- before
            adaptFeedSize(bytes: piece.count, nanos: after &- before)
            fed += piece.count
            if after &- start >= Self.sliceBudgetNanos { break }
        }
        let end = now()
        stats.slices += 1
        stats.bytesFed += fed
        stats.maxSliceNanos = max(stats.maxSliceNanos, end &- start)
        if fed > 0 { consumed(fed) }
        if !queue.isEmpty { scheduleSlice(after: Self.gapNanos) }
    }

    /// Sets the size of the next call so that it takes about `targetFeedNanos`.
    private func adaptFeedSize(bytes: Int, nanos: UInt64) {
        let sample = Double(bytes) / Double(max(1, nanos))
        let estimate = speed.map { $0 + Self.speedSampleWeight * (sample - $0) } ?? sample
        speed = estimate
        let wanted = estimate * Double(Self.targetFeedNanos)
        feedBytes = Int(min(Double(Self.maxFeedBytes), max(Double(Self.minFeedBytes), wanted)))
    }

    private func scheduleSlice(after delay: UInt64) {
        guard !scheduled, !stopped else { return }
        scheduled = true
        schedule(delay) { [weak self] in self?.runSlice() }
    }
}

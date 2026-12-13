// A flood of 10 MB through the real pump into the real SwiftTerm view, with a fake daemon that obeys the credit window.
// The test waits for the end of the flood, not for a timer. It measures the main thread while the flood runs.
// It runs in the real-time pass of scripts/test.sh: CPU-bound parallel tests would skew the wall-clock numbers.
import Dispatch
import Foundation
import OrchCore
import Testing

@testable import OrchUI

/// The CPU time of the calling thread in nanoseconds. It does not count the time in which another process has the CPU.
/// The flood test reads the main thread with it, so the result does not depend on the load of the machine.
nonisolated func threadCPUNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

/// A daemon that sends a fixed amount of output and never exceeds the credit that the pane returned.
@MainActor
final class FloodDaemon: TerminalStreamProviding {
    let total: Int
    let window: Int
    private(set) var sent = 0
    private(set) var credit: Int
    private(set) var consumed = 0
    /// The most bytes that were in flight (sent and not yet returned) at one time.
    private(set) var maxOutstanding = 0
    private(set) var creditViolations = 0
    private var emit: (@MainActor (StreamEvent) -> Void)?
    private var done: (@MainActor () -> Void)?
    private let payload: [UInt8]
    private static let chunk = 16_384

    init(total: Int, window: Int = TerminalPaneModel.window) {
        self.total = total
        self.window = window
        self.credit = window
        self.payload = syntheticOutput(bytes: total)
    }

    func whenDone(_ done: @escaping @MainActor () -> Void) { self.done = done }

    func openTerminalStream(
        _ request: StreamRequest, onEvent: @escaping @MainActor (StreamEvent) -> Void
    ) -> any TerminalStreamControlling {
        emit = onEvent
        let control = FloodControl(daemon: self)
        DispatchQueue.main.async { MainActor.assumeIsolated {
            onEvent(.opened(StreamInfo(stream: "flood", resumed: false, cols: request.cols, rows: request.rows, snapshot: .none)))
            self.sendWhilePossible()
        } }
        return control
    }

    func returned(_ bytes: Int) {
        consumed += bytes
        credit += bytes
        if credit > window { creditViolations += 1 }
        // The next frames come from the socket, in a later turn of the main queue.
        DispatchQueue.main.async { MainActor.assumeIsolated { self.sendWhilePossible() } }
        if consumed == total { done?() }
    }

    private func sendWhilePossible() {
        while sent < total, credit > 0 {
            let size = min(Self.chunk, credit, total - sent)
            credit -= size
            emit?(.output(Array(payload[sent..<(sent + size)])))
            sent += size
            maxOutstanding = max(maxOutstanding, window - credit)
        }
    }
}

@MainActor
final class FloodControl: TerminalStreamControlling {
    unowned let daemon: FloodDaemon
    init(daemon: FloodDaemon) { self.daemon = daemon }
    func consumed(_ bytes: Int) { daemon.returned(bytes) }
    func sendInput(_ bytes: [UInt8]) -> Bool { true }
    func resize(cols: Int, rows: Int) {}
    func close() {}
}

/// Records the time between two ticks of a timer on the main queue. A busy main thread makes a long gap.
@MainActor
final class Heartbeat {
    private var timer: DispatchSourceTimer?
    private var last = DispatchTime.now().uptimeNanoseconds
    private(set) var maxGapNanos: UInt64 = 0
    private(set) var gaps: [UInt64] = []
    var ticks: Int { gaps.count }

    /// The gap that `percent` of 100 ticks stay below.
    func gap(percentile percent: Int) -> UInt64 {
        guard !gaps.isEmpty else { return 0 }
        return gaps.sorted()[min(gaps.count - 1, gaps.count * percent / 100)]
    }

    /// The gap that 99 of 100 ticks stay below.
    var p99GapNanos: UInt64 { gap(percentile: 99) }

    /// The interval of the timer. Reason: a quarter of one frame at 60 Hz; a gap above it shows main thread work.
    static let intervalNanos: UInt64 = 4_000_000

    func start() {
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now(), repeating: .nanoseconds(Int(Self.intervalNanos)), leeway: .nanoseconds(0))
        source.setEventHandler { [self] in
            MainActor.assumeIsolated {
                let now = DispatchTime.now().uptimeNanoseconds
                maxGapNanos = max(maxGapNanos, now &- last)
                gaps.append(now &- last)
                last = now
            }
        }
        last = DispatchTime.now().uptimeNanoseconds
        source.resume()
        timer = source
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}

@MainActor
@Suite("Terminal flood")
struct TerminalFloodTests {
    /// Flood size.
    static let floodBytes = 10 * 1_048_576
    /// The most main thread CPU time that one slice may use, in nanoseconds.
    /// 8 ms in one run loop turn at p99. The pump budget is 4 ms, and one parser call adds about 1 ms.
    /// The test measures CPU time and not wall time: another process can preempt the test thread for a long time
    /// when the machine is busy, and that time is not work of the pump.
    static let maxSliceCPUNanos: UInt64 = 8_000_000
    @Test("a flood of 10 MB keeps the main thread free and returns each credit byte")
    func flood() async {
        // No snapshot test may hold the main thread while this test measures it.
        await MainThreadExclusion.shared.run { await self.floodBody() }
    }

    private func floodBody() async {
        let daemon = FloodDaemon(total: Self.floodBytes)
        // The pump reads the CPU clock of the main thread, so its slice statistics are work and not waiting.
        let model = TerminalPaneModel(
            target: testAgent, access: .interactive, provider: daemon,
            makePump: { feed, consumed in TerminalPump(feed: feed, consumed: consumed, now: threadCPUNanos) })
        let host = TerminalHostView(terminalFont: .monospacedSystemFont(ofSize: 12, weight: .regular))
        host.frame = CGRect(x: 0, y: 0, width: 800, height: 450)
        host.terminalView.terminalDelegate = TerminalSurface.Coordinator(model: model)
        model.bind(host)
        host.layoutSubtreeIfNeeded()
        let heartbeat = Heartbeat()
        let started = DispatchTime.now().uptimeNanoseconds
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            daemon.whenDone { continuation.resume() }
            heartbeat.start()
            model.start(cols: host.terminalView.getTerminal().cols, rows: host.terminalView.getTerminal().rows)
        }
        heartbeat.stop()
        let elapsed = DispatchTime.now().uptimeNanoseconds &- started
        let stats = model.pumpStatsForTest
        let megabytesPerSecond = Double(Self.floodBytes) / 1_048_576 / (Double(elapsed) / 1e9)
        print(
            "flood: \(Self.floodBytes) bytes in \(elapsed / 1_000_000) ms (\(Int(megabytesPerSecond)) MiB/s), "
                + "slices \(stats.slices), max slice CPU \(stats.maxSliceNanos / 1_000) us, max feed CPU \(stats.maxFeedNanos / 1_000) us, mean feed CPU \(stats.totalFeedNanos / UInt64(max(1, stats.feeds)) / 1_000) us, feeds \(stats.feeds), "
                + "heartbeat ticks \(heartbeat.ticks), p50 gap \(heartbeat.gap(percentile: 50) / 1_000) us, p90 gap \(heartbeat.gap(percentile: 90) / 1_000) us, p99 main thread gap \(heartbeat.p99GapNanos / 1_000) us, max main thread gap \(heartbeat.maxGapNanos / 1_000) us")

        #expect(daemon.sent == Self.floodBytes)
        #expect(daemon.consumed == Self.floodBytes)
        #expect(daemon.creditViolations == 0)
        #expect(daemon.maxOutstanding <= daemon.window)
        #expect(stats.bytesFed == Self.floodBytes)
        // One slice never used more than the B3 budget of main thread CPU time.
        #expect(stats.maxSliceNanos <= Self.maxSliceCPUNanos, "longest slice \(stats.maxSliceNanos / 1_000) us of CPU")
        // The pump gave the run loop a gap after each slice (`TerminalPumpTests.sliceBudget` checks the gap).
        #expect(stats.slices > 100)
        // The terminal parsed the text: the last visible line holds synthetic output.
        let terminal = host.terminalView.getTerminal()
        let lines = (0..<terminal.rows).compactMap { terminal.getLine(row: $0)?.translateToString(trimRight: true) }
        #expect(lines.contains { $0.contains("of synthetic output") })
    }
}

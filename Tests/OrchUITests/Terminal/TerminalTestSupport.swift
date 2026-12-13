// Fakes for the terminal tests: a stream provider, a stream control, a manual scheduler and a fake clock.
import OrchCore

@testable import OrchUI

/// A stream control that records what the pane does.
@MainActor
final class FakeTerminalControl: TerminalStreamControlling {
    let request: StreamRequest
    let emit: @MainActor (StreamEvent) -> Void
    private(set) var consumedTotal = 0
    private(set) var inputs: [[UInt8]] = []
    private(set) var resizes: [(cols: Int, rows: Int)] = []
    private(set) var closeCount = 0
    /// What `sendInput` returns.
    var acceptsInput = true
    /// Called after each `consumed`.
    var onConsumed: ((Int) -> Void)?

    init(request: StreamRequest, emit: @escaping @MainActor (StreamEvent) -> Void) {
        self.request = request
        self.emit = emit
    }

    func consumed(_ bytes: Int) {
        consumedTotal += bytes
        onConsumed?(bytes)
    }

    func sendInput(_ bytes: [UInt8]) -> Bool {
        guard acceptsInput else { return false }
        inputs.append(bytes)
        return true
    }

    func resize(cols: Int, rows: Int) { resizes.append((cols, rows)) }
    func close() { closeCount += 1 }
}

/// A provider that records the requests and gives out fake controls.
@MainActor
final class FakeTerminalProvider: TerminalStreamProviding {
    private(set) var controls: [FakeTerminalControl] = []
    var requests: [StreamRequest] { controls.map(\.request) }

    func openTerminalStream(
        _ request: StreamRequest, onEvent: @escaping @MainActor (StreamEvent) -> Void
    ) -> any TerminalStreamControlling {
        let control = FakeTerminalControl(request: request, emit: onEvent)
        controls.append(control)
        return control
    }

    /// The control of the newest stream.
    var last: FakeTerminalControl? { controls.last }
}

/// Collects the scheduled work of a pump. A test runs it by hand.
@MainActor
final class ManualScheduler {
    private(set) var pending: [(delay: UInt64, work: @MainActor () -> Void)] = []

    func schedule(_ delay: UInt64, _ work: @escaping @MainActor () -> Void) {
        pending.append((delay, work))
    }

    /// Runs the oldest scheduled work. Returns its delay, or `nil` when nothing waits.
    @discardableResult
    func runNext() -> UInt64? {
        guard !pending.isEmpty else { return nil }
        let item = pending.removeFirst()
        item.work()
        return item.delay
    }

    /// Runs work until nothing waits. Returns the delays in order.
    func runAll(limit: Int = 100_000) -> [UInt64] {
        var delays: [UInt64] = []
        while delays.count < limit, let delay = runNext() { delays.append(delay) }
        return delays
    }
}

/// A clock that only the tests move.
@MainActor
final class FakeClock {
    var nanos: UInt64 = 0
    func now() -> UInt64 { nanos }
}

/// A sink that records what it gets and costs a fixed time for each byte.
@MainActor
final class RecordingSink: TerminalSink {
    private(set) var received: [UInt8] = []
    private(set) var clears = 0
    private(set) var feedCalls = 0
    private(set) var largestFeed = 0
    var clock: FakeClock?
    var nanosPerByte: UInt64 = 0
    var onFeed: ((ArraySlice<UInt8>) -> Void)?

    func feed(_ bytes: ArraySlice<UInt8>) {
        feedCalls += 1
        largestFeed = max(largestFeed, bytes.count)
        received.append(contentsOf: bytes)
        clock?.nanos += UInt64(bytes.count) * nanosPerByte
        onFeed?(bytes)
    }

    func clearScreen() {
        clears += 1
        received.removeAll()
    }
}

/// The entity key of the agent in the tests.
let testAgent = EntityKey(kind: "agent", id: "a1")

/// `count` bytes of synthetic colored output. The text has no real data.
func syntheticOutput(bytes count: Int) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(count + 128)
    var line = 0
    while out.count < count {
        let color = 31 + line % 7
        out.append(contentsOf: Array("\u{1b}[\(color)mline \(line) of synthetic output\u{1b}[0m abcdefghijklmnopqrstuvwxyz 0123456789\r\n".utf8))
        line += 1
    }
    return Array(out.prefix(count))
}

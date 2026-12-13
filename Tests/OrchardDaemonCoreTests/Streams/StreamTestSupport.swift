import Foundation
@testable import OrchCore
import OrchardDaemonCore
import Synchronization
import Testing

/// The longest wait of `waitUntil`. A healthy run needs a few ms. The bound is for a machine under load.
let streamWaitBound: Duration = .seconds(20)

/// Waits until the condition holds, and checks it each 2 ms. It records an issue after the bound.
@discardableResult
func waitUntil(
    _ what: String, bound: Duration = streamWaitBound, sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: bound)
    while clock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("no success in \(bound): \(what)", sourceLocation: sourceLocation)
    return false
}

/// One call of a stream output, in the order that the provider made it.
enum OutputCall: Sendable, Equatable {
    case write([UInt8])
    case snapshot([UInt8])
    case size(Int, Int)
    case end(StreamCloseCode)
}

/// A stream output that records each call.
actor RecordingOutput: StreamOutput {
    private(set) var calls: [OutputCall] = []

    func write(_ bytes: [UInt8]) { calls.append(.write(bytes)) }
    func snapshot(_ bytes: [UInt8]) { calls.append(.snapshot(bytes)) }
    func size(cols: Int, rows: Int) { calls.append(.size(cols, rows)) }
    func end(_ code: StreamCloseCode) { calls.append(.end(code)) }

    var snapshots: [String] {
        calls.compactMap { if case .snapshot(let bytes) = $0 { return String(decoding: bytes, as: UTF8.self) } else { return nil } }
    }

    var writes: [[UInt8]] {
        calls.compactMap { if case .write(let bytes) = $0 { return bytes } else { return nil } }
    }

    var ended: StreamCloseCode? {
        for case .end(let code) in calls { return code }
        return nil
    }

    var endCount: Int { calls.filter { if case .end = $0 { return true } else { return false } }.count }

    /// The calls with the byte counts only, so a long flood stays small in a failure message.
    var shape: [String] {
        calls.map {
            switch $0 {
            case .write(let bytes): return "w\(bytes.count)"
            case .snapshot(let bytes): return "s\(bytes.count)"
            case .size(let c, let r): return "z\(c)x\(r)"
            case .end(let code): return "e:\(code.wireValue)"
            }
        }
    }
}

/// The byte of the fake terminal at an offset. A view can check each byte from its position alone.
func terminalByte(at offset: UInt64) -> UInt8 {
    UInt8(truncatingIfNeeded: (offset &* 31) &+ (offset >> 8) &+ 7)
}

private let terminalPeriod = 65_536
private let terminalPattern: [UInt8] = (0..<UInt64(2 * terminalPeriod)).map { terminalByte(at: $0) }

/// The bytes of the fake terminal from an offset. A table lookup keeps a flood cheap in a debug build.
func terminalBytes(from offset: UInt64, count: Int) -> [UInt8] {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(count)
    var position = offset
    var left = count
    while left > 0 {
        let start = Int(position % UInt64(terminalPeriod))
        let part = min(left, terminalPeriod)
        bytes.append(contentsOf: terminalPattern[start..<(start + part)])
        position += UInt64(part)
        left -= part
    }
    return bytes
}

/// The screen of the fake pane: its offset as text.
func screenBytes(offset: UInt64) -> [UInt8] {
    Array("SNAP@\(offset);".utf8)
}

func screenOffset(_ bytes: [UInt8]) -> UInt64? {
    let text = String(decoding: bytes, as: UTF8.self)
    guard text.hasPrefix("SNAP@"), text.hasSuffix(";") else { return nil }
    return UInt64(text.dropFirst(5).dropLast())
}

/// A fake pane feed. It makes events only when `next` asks, as a real feed must.
///
/// Scripted events go out first, in order. Then the flood goes out in chunks of 64 KiB, made on demand.
/// A screen request is answered before the next byte, with the screen of the bytes given so far.
final class FakeFeed: PaneFeed, @unchecked Sendable {
    private struct State {
        var queue: [PaneEvent] = []
        var floodLeft = 0
        var floodChunk = PaneFeedLimits.maxEventBytes
        var given: UInt64 = 0
        var screenRequested = false
        var closed = false
        var closeCalls = 0
        var screenRequests = 0
    }

    private let state = Mutex(State())
    private let wakeSignal: AsyncStream<Void>.Continuation
    // One task calls `next`, so the iterator has one user.
    nonisolated(unsafe) private var iterator: AsyncStream<Void>.AsyncIterator

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        wakeSignal = continuation
        iterator = stream.makeAsyncIterator()
    }

    /// Adds bytes. The fake counts them as given when `next` returns them.
    func emit(_ bytes: [UInt8]) {
        state.withLock { $0.queue.append(.bytes(bytes)) }
        wakeSignal.yield(())
    }

    func emit(_ event: PaneEvent) {
        state.withLock { $0.queue.append(event) }
        wakeSignal.yield(())
    }

    /// Starts a flood of `count` bytes, made on demand.
    func flood(_ count: Int) {
        state.withLock { $0.floodLeft += count }
        wakeSignal.yield(())
    }

    var given: UInt64 { state.withLock { $0.given } }
    var isClosed: Bool { state.withLock { $0.closed } }
    var closeCalls: Int { state.withLock { $0.closeCalls } }
    var screenRequests: Int { state.withLock { $0.screenRequests } }

    private func take() -> PaneEvent?? {
        state.withLock { state in
            if state.closed { return .some(nil) }
            if state.screenRequested {
                state.screenRequested = false
                return .some(.screen(screenBytes(offset: state.given)))
            }
            if !state.queue.isEmpty {
                let event = state.queue.removeFirst()
                if case .bytes(let bytes) = event { state.given += UInt64(bytes.count) }
                return .some(event)
            }
            if state.floodLeft > 0 {
                let count = min(state.floodLeft, state.floodChunk)
                let bytes = terminalBytes(from: state.given, count: count)
                state.floodLeft -= count
                state.given += UInt64(count)
                return .some(.bytes(bytes))
            }
            return nil
        }
    }

    func next() async -> PaneEvent? {
        while true {
            if let event = take() { return event }
            _ = await iterator.next()
        }
    }

    func requestScreen() async {
        state.withLock {
            $0.screenRequested = true
            $0.screenRequests += 1
        }
        wakeSignal.yield(())
    }

    func close() async {
        state.withLock {
            $0.closed = true
            $0.closeCalls += 1
        }
        wakeSignal.yield(())
        wakeSignal.finish()
    }
}

/// A fake pane source. It records the input and the resize requests, and it never touches a real pane.
final class FakePaneSource: PaneSource, @unchecked Sendable {
    private struct State {
        var feeds: [String: FakeFeed] = [:]
        var missing: Set<String> = []
        var failing: Set<String> = []
        var sent: [(pane: PaneKey, inputs: [PaneInput])] = []
        var resizes: [[Int]] = []
        var resizeOutcome: PaneResizeOutcome = .ignored(note: "the fake pane has a fixed size")
        var attaches = 0
    }

    private let state = Mutex(State())

    /// The feed of a pane. It exists after `attach`, or after this call makes it.
    func feed(_ pane: String) -> FakeFeed {
        state.withLock { state in
            if let feed = state.feeds[pane] { return feed }
            let feed = FakeFeed()
            state.feeds[pane] = feed
            return feed
        }
    }

    func setMissing(_ pane: String) { state.withLock { _ = $0.missing.insert(pane) } }
    func setFailing(_ pane: String) { state.withLock { _ = $0.failing.insert(pane) } }
    func setResize(_ outcome: PaneResizeOutcome) { state.withLock { $0.resizeOutcome = outcome } }

    var sent: [[PaneInput]] { state.withLock { $0.sent.map(\.inputs) } }
    var sentPanes: [String] { state.withLock { $0.sent.map(\.pane.pane) } }
    var resizes: [[Int]] { state.withLock { $0.resizes } }
    var attaches: Int { state.withLock { $0.attaches } }

    func attach(pane: PaneKey, cols: Int, rows: Int) async -> Result<PaneAttachment, PaneAttachFailure> {
        let missing = state.withLock { state -> Bool? in
            state.attaches += 1
            if state.failing.contains(pane.pane) { return nil }
            return state.missing.contains(pane.pane)
        }
        guard let missing else { return .failure(.failed("the fake pane fails")) }
        if missing { return .failure(.notFound) }
        return .success(PaneAttachment(feed: feed(pane.pane), cols: cols, rows: rows))
    }

    func send(pane: PaneKey, inputs: [PaneInput]) async -> Bool {
        state.withLock { $0.sent.append((pane, inputs)) }
        return true
    }

    func resize(pane: PaneKey, cols: Int, rows: Int) async -> PaneResizeOutcome {
        state.withLock {
            $0.resizes.append([cols, rows])
            return $0.resizeOutcome
        }
    }
}

/// A manual clock for the waits of the providers. `tick()` ends one wait. No test waits for a real timer.
final class TickGate: Sendable {
    private let continuation: AsyncStream<Void>.Continuation
    private let stream: AsyncStream<Void>

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .unbounded)
    }

    /// Ends one wait of the provider now, or the next one.
    func tick() { continuation.yield(()) }

    /// The `sleep` closure of a provider. One task uses it.
    var sleep: @Sendable (Duration) async -> Void {
        let stream = stream
        let box = IteratorBox(stream.makeAsyncIterator())
        return { _ in await box.next() }
    }
}

/// Holds the iterator of a `TickGate` for one waiting task.
final class IteratorBox: @unchecked Sendable {
    private var iterator: AsyncStream<Void>.AsyncIterator

    init(_ iterator: AsyncStream<Void>.AsyncIterator) { self.iterator = iterator }

    func next() async { _ = await iterator.next() }
}

/// A `ServerHub.StreamOpenRequest` for a test.
func openRequest(
    stream: String = "s1", kind: StreamKind, agent: String = "auth-fixes", mode: StreamMode = .readWrite, cols: Int = 80, rows: Int = 24
) -> ServerHub.StreamOpenRequest {
    ServerHub.StreamOpenRequest(
        stream: stream, kind: kind, target: EntityKey(kind: "agent", id: agent), cols: cols, rows: rows, mode: mode,
        client: ClientInfo(name: "test-app", version: "0.1.0", instance: "app-1"), peer: .unix)
}

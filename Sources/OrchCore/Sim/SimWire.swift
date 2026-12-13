/// One direction of a simulated byte link, as a pure value: bytes go in with a time, and come out at a later time.
///
/// It applies a `FaultPlan`: split, delay, stall, close at a byte, slow reader.
/// It reads no clock. The same plan and the same calls give the same result, so a failing seed repeats.
/// A test of the state machines uses it directly. `SimLink` of `OrchTransport` wraps two of them for the drivers.
public struct SimWire: Sendable {
    /// What the reader gets.
    public enum Event: Sendable, Equatable {
        /// Bytes that arrived.
        case bytes([UInt8])
        /// The end of the link. Nothing arrives after it.
        case closed
    }

    private struct Piece: Sendable {
        var at: Instant
        var bytes: [UInt8]
        var isClose = false
    }

    private let plan: FaultPlan
    private var random: SeededRandom
    private var queue: [Piece] = []
    private var head = 0
    private var written = 0
    private var lastArrival = Instant(milliseconds: .min)
    private var writerClosed = false
    private var stalled = false
    private var nextReadAt = Instant(milliseconds: .min)

    /// The count of bytes that the writer gave and the reader did not take yet. A stalled wire keeps them for ever.
    public private(set) var inFlightBytes = 0
    /// `true` after the reader got `closed`.
    public private(set) var readerSawClose = false

    /// Creates a wire with a plan.
    public init(plan: FaultPlan = .none) {
        self.plan = plan
        self.random = SeededRandom(seed: plan.seed)
    }

    /// `false` after `close`, or after the plan closed the wire.
    public var isOpen: Bool { !writerClosed }

    /// `true` when the plan stalled the wire: bytes go in and never come out.
    public var isStalled: Bool { stalled }

    /// The writer gives bytes at the time `now`. Bytes for a closed wire are dropped.
    public mutating func write(_ bytes: [UInt8], now: Instant) {
        var rest = bytes[...]
        while !rest.isEmpty, !writerClosed {
            if let stall = plan.stallAfterBytes, written >= stall { stalled = true }
            if stalled {
                // A half-open link: the bytes fill the buffers and never arrive.
                inFlightBytes += rest.count
                written += rest.count
                return
            }
            if let close = plan.closeAfterBytes, written >= close {
                closeNow(now: now)
                return
            }
            var count = rest.count
            if let maxPiece = plan.maxPiece { count = min(count, random.next(in: 1...max(1, maxPiece))) }
            if let stall = plan.stallAfterBytes { count = min(count, stall - written) }
            if let close = plan.closeAfterBytes { count = min(count, close - written) }
            enqueue(Piece(at: arrival(now: now), bytes: Array(rest.prefix(count))))
            written += count
            inFlightBytes += count
            rest = rest.dropFirst(count)
        }
        if let close = plan.closeAfterBytes, written >= close, !writerClosed { closeNow(now: now) }
    }

    /// The writer closes its end. The reader gets `closed` after the bytes that are on their way.
    /// A stalled wire never delivers the close.
    public mutating func close(now: Instant) {
        guard !writerClosed else { return }
        closeNow(now: now)
    }

    /// The reader takes the next event that arrived at or before `now`, or `nil`.
    ///
    /// With no slow reader, one event holds one piece of the writer.
    /// A slow reader takes the bytes of several pieces in one read, up to its byte count, as a socket read does.
    public mutating func read(now: Instant) -> Event? {
        guard !readerSawClose, head < queue.count, queue[head].at <= now, nextReadAt <= now else { return nil }
        if queue[head].isClose {
            readerSawClose = true
            queue = []
            head = 0
            return .closed
        }
        guard let slow = plan.slowReader else {
            let bytes = queue[head].bytes
            advance()
            inFlightBytes -= bytes.count
            return .bytes(bytes)
        }
        nextReadAt = now + max(1, slow.everyMs)
        let limit = max(1, slow.bytes)
        var bytes: [UInt8] = []
        while bytes.count < limit, head < queue.count, queue[head].at <= now, !queue[head].isClose {
            let room = limit - bytes.count
            if queue[head].bytes.count > room {
                // The rest of the piece stays at the head of the queue.
                bytes.append(contentsOf: queue[head].bytes[..<room])
                queue[head].bytes.removeFirst(room)
            } else {
                bytes.append(contentsOf: queue[head].bytes)
                advance()
            }
        }
        inFlightBytes -= bytes.count
        return .bytes(bytes)
    }

    private mutating func advance() {
        head += 1
        if head == queue.count {
            queue.removeAll(keepingCapacity: true)
            head = 0
        }
    }

    /// The earliest time at which `read` gives an event, or `nil` when nothing is on its way.
    public var nextEventAt: Instant? {
        guard !readerSawClose, head < queue.count else { return nil }
        return max(queue[head].at, nextReadAt)
    }

    private mutating func arrival(now: Instant) -> Instant {
        var delay = plan.delayMs.lowerBound
        if plan.delayMs.upperBound > plan.delayMs.lowerBound {
            delay += Int64(random.next(below: UInt64(plan.delayMs.upperBound - plan.delayMs.lowerBound) + 1))
        }
        // A later byte never passes an earlier one.
        let at = max(lastArrival, now + max(0, delay))
        lastArrival = at
        return at
    }

    private mutating func enqueue(_ piece: Piece) {
        queue.append(piece)
    }

    private mutating func closeNow(now: Instant) {
        writerClosed = true
        if stalled { return }
        enqueue(Piece(at: arrival(now: now), bytes: [], isClose: true))
    }
}

/// The daemon side of one stream instance: the output ring, the send position, the credit and the snapshot.
///
/// Guarantees:
/// - A frame is never larger than the credit, and never holds more than `maxChunk` bytes.
/// - `DATA` offsets are continuous. After a drop, a snapshot with `RESET` comes before the next `DATA` frame.
/// - The memory has a bound: the ring, plus one snapshot.
/// - `append` never waits. The daemon always reads the output of the terminal.
public struct StreamSender: Sendable {
    private enum Phase: Sendable, Equatable {
        /// `DATA` flows from `sendOffset`.
        case flowing
        /// Bytes that waited were dropped. A new snapshot starts when the credit allows one full chunk.
        case lost
        /// The owner must give a snapshot with `setSnapshot`. `DATA` waits.
        case awaitingSnapshot
    }

    private struct PendingSnapshot: Sendable, Equatable {
        var bytes: [UInt8]
        var sent = 0
        /// The offset at which `DATA` continues after the snapshot.
        var offset: UInt64
    }

    /// What the stream can send first, and after a drop.
    public let snapshotKind: SnapshotKind
    /// The largest byte count of one frame.
    public let maxChunk: Int
    /// The largest byte count of a `tail` snapshot. It is one standard window.
    public let tailBytes: Int
    /// The credit that a new snapshot after a drop waits for: one chunk, or half the window when that is smaller.
    /// Reason: the client grants after it took half a window, so a larger value can wait for ever.
    public private(set) var snapshotThreshold: Int

    private var ring: ByteRing
    private var credit: SendCredit
    private var phase: Phase
    private var pending: PendingSnapshot?
    private var requestDue = false

    /// The offset of the next `DATA` byte.
    public private(set) var sendOffset: UInt64

    /// Creates the sender of a new stream instance. The output starts at offset 0.
    /// - Parameters:
    ///   - window: the credit window that the client asked for.
    ///   - snapshotKind: `screen` needs `setSnapshot` from the owner; `tail` and `none` need nothing.
    ///   - limits: the ring size, the chunk size and the tail size (`limits.window`).
    public init(window: Int, snapshotKind: SnapshotKind, limits: Limits = .standard) {
        self.snapshotKind = snapshotKind
        self.maxChunk = limits.maxChunk
        self.tailBytes = limits.window
        self.ring = ByteRing(capacity: limits.streamRing)
        self.credit = SendCredit(window: window)
        self.snapshotThreshold = StreamSender.threshold(window: window, maxChunk: limits.maxChunk)
        self.sendOffset = 0
        self.phase = .flowing
        startSnapshot()
    }

    private static func threshold(window: Int, maxChunk: Int) -> Int {
        max(1, min(maxChunk, window / 2))
    }

    /// The offset after the newest output byte.
    public var endOffset: UInt64 { ring.endOffset }

    /// The credit that the client gave and the sender did not use yet.
    public var availableCredit: Int { credit.available }

    /// `true` when each output byte went out and no snapshot waits.
    public var isDrained: Bool { pending == nil && phase == .flowing && sendOffset == ring.endOffset }

    /// `true` when the stream cannot continue without a new snapshot of the provider (kind `screen` only).
    /// After the end of the provider, such a stream has nothing more to send.
    public var waitsForProvider: Bool { snapshotKind == .screen && pending == nil && phase != .flowing }

    /// `true` when the stream has no byte to send now or later, if the provider gives no more output and no snapshot.
    public var hasNothingMore: Bool { isDrained || waitsForProvider }

    /// `true` when `nextFrame` can give a frame now.
    public var canSend: Bool {
        if let pending { return pending.sent == pending.bytes.count || credit.available > 0 }
        switch phase {
        case .flowing: return sendOffset < ring.endOffset && credit.available > 0
        case .lost: return snapshotKind != .screen && credit.available >= snapshotThreshold
        case .awaitingSnapshot: return false
        }
    }

    /// Adds output bytes of the terminal. It never fails and never waits.
    public mutating func append(_ bytes: [UInt8]) {
        ring.append(bytes)
        noteLoss()
    }

    /// Gives a snapshot of the state after each byte that `append` got so far.
    ///
    /// The snapshot goes out first, with `RESET`. `DATA` continues at the current end offset.
    /// A snapshot that was on its way is replaced.
    public mutating func setSnapshot(_ bytes: [UInt8]) {
        pending = PendingSnapshot(bytes: bytes, offset: ring.endOffset)
        sendOffset = ring.endOffset
        phase = .flowing
        requestDue = false
    }

    /// Adds credit from `stream.credit`. Returns `false` when the client gave more than the window.
    public mutating func grant(_ bytes: Int) -> Bool {
        credit.grant(bytes)
    }

    /// Returns `true` one time when the owner must ask the provider for a new snapshot (kind `screen` only).
    /// The owner then calls `setSnapshot` with the answer.
    public mutating func takeSnapshotRequest() -> Bool {
        if phase == .lost, snapshotKind == .screen, credit.available >= snapshotThreshold {
            phase = .awaitingSnapshot
            requestDue = true
        }
        guard requestDue else { return false }
        requestDue = false
        return true
    }

    /// Continues the stream for a client that returns, at the offset that the client gives.
    /// Returns `false` and changes nothing when the ring does not hold the byte at `offset` any more.
    public mutating func resume(at offset: UInt64, window: Int) -> Bool {
        guard ring.contains(offset: offset) else { return false }
        credit = SendCredit(window: window)
        snapshotThreshold = StreamSender.threshold(window: window, maxChunk: maxChunk)
        pending = nil
        requestDue = false
        sendOffset = offset
        phase = .flowing
        return true
    }

    /// Starts the stream again for a client that cannot resume: a new window, and a snapshot of its kind.
    public mutating func restart(window: Int) {
        credit = SendCredit(window: window)
        snapshotThreshold = StreamSender.threshold(window: window, maxChunk: maxChunk)
        pending = nil
        requestDue = false
        phase = .flowing
        startSnapshot()
    }

    /// Makes the next frame of the stream, or returns `nil` when no credit or no data is present.
    public mutating func nextFrame(sid: UInt32) -> StreamFrame? {
        if phase == .lost, pending == nil, snapshotKind != .screen, credit.available >= snapshotThreshold {
            // The drop rule for a stream with no screen snapshot: the tail of the ring, or only the mark.
            phase = .flowing
            startSnapshot()
        }
        if var snapshot = pending {
            let rest = snapshot.bytes.count - snapshot.sent
            let count = min(maxChunk, rest, credit.available)
            guard count > 0 || rest == 0 else { return nil }
            guard credit.consume(count) else { return nil }
            var flags: StreamFrameFlags = []
            if snapshot.sent == 0 { flags.insert(.reset) }
            if count == rest { flags.insert(.last) }
            let bytes = Array(snapshot.bytes[snapshot.sent..<(snapshot.sent + count)])
            snapshot.sent += count
            if count == rest {
                pending = nil
                noteLoss()
            } else {
                pending = snapshot
            }
            return StreamFrame(header: StreamFrameHeader(type: .snapshot, flags: flags, sid: sid, offset: snapshot.offset), bytes: bytes)
        }
        guard phase == .flowing else { return nil }
        let waiting = ring.endOffset - sendOffset
        let count = Int(min(UInt64(min(maxChunk, credit.available)), waiting))
        guard count > 0, let bytes = ring.read(from: sendOffset, maxCount: count), credit.consume(bytes.count) else { return nil }
        let frame = StreamFrame(header: StreamFrameHeader(type: .data, sid: sid, offset: sendOffset), bytes: bytes)
        sendOffset += UInt64(bytes.count)
        return frame
    }

    /// Starts the first snapshot of an attach, by the kind of the stream.
    private mutating func startSnapshot() {
        switch snapshotKind {
        case .screen:
            phase = .awaitingSnapshot
            requestDue = true
            sendOffset = ring.endOffset
        case .tail:
            pending = PendingSnapshot(bytes: ring.tail(maxCount: tailBytes), offset: ring.endOffset)
            sendOffset = ring.endOffset
        case .none, .unrecognized:
            // No picture exists. After a drop, an empty snapshot marks the jump of the offset.
            if sendOffset != ring.endOffset {
                pending = PendingSnapshot(bytes: [], offset: ring.endOffset)
                sendOffset = ring.endOffset
            }
        }
    }

    /// The drop rule: when the ring lost a byte that did not go out yet, the bytes that wait are dropped.
    private mutating func noteLoss() {
        if phase == .flowing, pending == nil, sendOffset < ring.startOffset { phase = .lost }
    }
}

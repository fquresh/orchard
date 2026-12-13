/// A fault of the daemon on one stream. The client closes the stream and opens it again with no resume.
public enum StreamFault: Error, Equatable, Sendable {
    /// A `DATA` frame came with another offset than the expected one.
    case offset(expected: UInt64, got: UInt64)
    /// The daemon sent more bytes than the credit.
    case credit
    /// A frame came that is not legal in the state of the stream.
    case unexpected(String)
}

/// The client side of one open stream: the offset check, the snapshot state and the grants.
///
/// Guarantees:
/// - It gives each output byte one time and in order, or it throws a `StreamFault`.
/// - It never accepts more bytes than the window that it granted.
public struct StreamReceiver: Sendable, Equatable {
    /// What the view must do with a frame.
    public enum Output: Sendable, Equatable {
        /// Clear the view. A snapshot starts.
        case reset
        /// Bytes for the view.
        case bytes([UInt8])
        /// The snapshot is complete.
        case snapshotComplete
    }

    private var window: ReceiveWindow
    private var inSnapshot = false
    /// `true` until the first snapshot of an attach with no resume is complete.
    private var needsSnapshot: Bool
    /// The bytes that the view did not take yet and that came before this attach. They get no grant.
    private var carried: Int

    /// The offset of the next `DATA` byte.
    public private(set) var expectedOffset: UInt64

    /// Creates the receiver for an attach.
    /// - Parameters:
    ///   - window: the window of `stream.open`.
    ///   - offset: the `offset` of `stream.opened`.
    ///   - expectsSnapshot: `true` when the daemon sends a snapshot first (`resumed` is `false` and the kind is not `none`).
    ///   - carried: bytes of an earlier attach that the view did not take yet.
    public init(window: Int, offset: UInt64, expectsSnapshot: Bool = false, carried: Int = 0) {
        self.window = ReceiveWindow(window: window)
        self.expectedOffset = offset
        self.needsSnapshot = expectsSnapshot
        self.carried = max(0, carried)
    }

    /// The offset for a resume.
    /// It is `nil` before the first snapshot is complete and in the middle of a snapshot, where no resume is possible.
    public var resumeOffset: UInt64? { inSnapshot || needsSnapshot ? nil : expectedOffset }

    /// Checks one `DATA` or `SNAPSHOT` frame and returns what the view must do.
    public mutating func receive(_ frame: StreamFrame) throws(StreamFault) -> [Output] {
        guard window.received(frame.bytes.count) else { throw .credit }
        var out: [Output] = []
        switch frame.header.type {
        case .snapshot:
            if frame.header.flags.contains(.reset) {
                inSnapshot = true
                out.append(.reset)
            } else if !inSnapshot {
                throw .unexpected("a snapshot frame with no start")
            }
            if !frame.bytes.isEmpty { out.append(.bytes(frame.bytes)) }
            if frame.header.flags.contains(.last) {
                inSnapshot = false
                needsSnapshot = false
                expectedOffset = frame.header.offset
                out.append(.snapshotComplete)
            }
        case .data:
            guard !inSnapshot else { throw .unexpected("data inside a snapshot") }
            guard frame.header.offset == expectedOffset else {
                throw .offset(expected: expectedOffset, got: frame.header.offset)
            }
            expectedOffset += UInt64(frame.bytes.count)
            if !frame.bytes.isEmpty { out.append(.bytes(frame.bytes)) }
        case .input:
            throw .unexpected("an input frame from the daemon")
        }
        return out
    }

    /// Counts bytes that the view took. Returns the byte count for `stream.credit`, or `nil` when no grant is due.
    public mutating func consumed(_ bytes: Int) -> Int? {
        var count = max(0, bytes)
        let fromCarry = min(carried, count)
        carried -= fromCarry
        count -= fromCarry
        return window.consumed(count)
    }
}

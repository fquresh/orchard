/// The send order of one connection: control frames first, then bulk frames in round robin over the streams.
///
/// The owner pulls one frame at a time with `next`, when the socket took the frame before.
/// So a control frame waits for one bulk frame at most, and a bulk frame holds 16,384 payload bytes at most.
/// The scheduler holds control frames as bytes. It holds no bulk bytes: the owner makes a bulk frame at the moment of the pull.
public struct SendScheduler: Sendable {
    private struct ControlEntry: Sendable {
        var frame: [UInt8]
        var counted: Bool
    }

    private var control: [ControlEntry] = []
    private var controlStart = 0
    /// The streams that can have a bulk frame, in round robin order.
    private var ready: [UInt32] = []

    /// The byte count of the control frames that wait and that count for the queue limit.
    public private(set) var countedControlBytes = 0

    /// Creates an empty scheduler.
    public init() {}

    /// The count of control frames that wait.
    public var pendingControlFrames: Int { control.count - controlStart }

    /// `true` when a control frame waits, or a stream is marked ready.
    public var hasWork: Bool { pendingControlFrames > 0 || !ready.isEmpty }

    /// Puts a control frame at the end of the queue. The queue is strictly first in, first out.
    /// - Parameter counted: `false` for the frames of a sync, which do not count for the queue limit.
    public mutating func enqueueControl(_ frame: [UInt8], counted: Bool = true) {
        control.append(ControlEntry(frame: frame, counted: counted))
        if counted { countedControlBytes += frame.count }
    }

    /// Drops each control frame that waits. The owner uses it before the last `bye` of a slow consumer.
    public mutating func removeAllControl() {
        control.removeAll()
        controlStart = 0
        countedControlBytes = 0
    }

    /// Says that a stream can have a bulk frame now: it got data or credit.
    public mutating func markReady(_ sid: UInt32) {
        if !ready.contains(sid) { ready.append(sid) }
    }

    /// Removes a stream from the round robin order.
    public mutating func remove(_ sid: UInt32) {
        ready.removeAll { $0 == sid }
    }

    /// Returns the next frame for the socket, or `nil` when nothing can go out.
    ///
    /// - Parameter bulk: makes one bulk frame for a stream, or returns `nil` when the stream has no data or no credit.
    ///   A stream that returns `nil` leaves the order until `markReady` names it again.
    public mutating func next(bulk: (UInt32) -> [UInt8]?) -> [UInt8]? {
        if controlStart < control.count {
            let entry = control[controlStart]
            control[controlStart] = ControlEntry(frame: [], counted: false)
            controlStart += 1
            if entry.counted { countedControlBytes -= entry.frame.count }
            if controlStart == control.count {
                control.removeAll(keepingCapacity: true)
                controlStart = 0
            } else if controlStart > 1_024 {
                control.removeFirst(controlStart)
                controlStart = 0
            }
            return entry.frame
        }
        while !ready.isEmpty {
            let sid = ready.removeFirst()
            if let frame = bulk(sid) {
                ready.append(sid)
                return frame
            }
        }
        return nil
    }
}

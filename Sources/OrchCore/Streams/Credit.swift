/// The credit counter of a stream on the sender side.
///
/// It starts at the window. Each payload byte of a `DATA` or `SNAPSHOT` frame costs one credit.
/// The sender never sends a frame that is larger than the credit.
public struct SendCredit: Sendable, Equatable {
    /// The window of the stream, in bytes.
    public let window: Int
    /// The bytes that the sender can send now.
    public private(set) var available: Int

    /// Creates a counter with a full window.
    public init(window: Int) {
        self.window = max(0, window)
        self.available = max(0, window)
    }

    /// Takes credit for a frame. Returns `false` and takes nothing when the frame is larger than the credit.
    public mutating func consume(_ bytes: Int) -> Bool {
        guard bytes >= 0, bytes <= available else { return false }
        available -= bytes
        return true
    }

    /// Adds credit from a `stream.credit` message.
    /// Returns `false` when the grant would lift the credit above the window. The credit then stops at the window.
    public mutating func grant(_ bytes: Int) -> Bool {
        guard bytes >= 0 else { return false }
        if bytes > window - available {
            available = window
            return false
        }
        available += bytes
        return true
    }
}

/// The window of a stream on the receiver side.
///
/// It checks that the sender stays inside its credit, and it says when to send a grant.
/// The receiver grants what the view took, not what the socket received.
public struct ReceiveWindow: Sendable, Equatable {
    /// The window of the stream, in bytes.
    public let window: Int
    /// The bytes that the sender can still send before it needs a grant.
    public private(set) var senderCredit: Int
    /// The bytes that the view took since the last grant.
    public private(set) var consumedSinceGrant = 0

    /// Creates a window. The sender starts with the full window.
    public init(window: Int) {
        self.window = max(0, window)
        self.senderCredit = max(0, window)
    }

    /// Counts the payload bytes of a received frame. Returns `false` when the sender passed its credit.
    public mutating func received(_ bytes: Int) -> Bool {
        guard bytes >= 0, bytes <= senderCredit else { return false }
        senderCredit -= bytes
        return true
    }

    /// Counts bytes that the view took. Returns the byte count of the grant to send now, or `nil`.
    /// A grant goes out when the view took at least half a window since the last grant.
    /// A count above the bytes that the view holds stops at that count, so a grant never passes the window.
    public mutating func consumed(_ bytes: Int) -> Int? {
        let held = window - senderCredit - consumedSinceGrant
        consumedSinceGrant += min(max(0, bytes), max(0, held))
        guard consumedSinceGrant > 0, consumedSinceGrant >= window / 2 else { return nil }
        let grant = consumedSinceGrant
        consumedSinceGrant = 0
        senderCredit += grant
        return grant
    }
}

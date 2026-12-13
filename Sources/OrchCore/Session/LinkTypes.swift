/// The state of one link from the app to one daemon.
public enum LinkState: String, Sendable, Equatable, CaseIterable {
    /// The user removed the machine. No dial occurs.
    case disabled
    /// A dial runs. It ends after the connect timeout.
    case connecting
    /// The transport is ready. The client waits for `welcome`.
    case handshaking
    /// `welcome` arrived. The sync runs.
    case syncing
    /// The replica is current and commands are possible.
    case live
    /// No frame arrived for the stale time. The data is shown as old.
    case stale
    /// The link is down. A timer starts the next dial.
    case backoff
    /// The machine of the app sleeps. No timer runs.
    case suspended
}

/// An outside event that starts a dial at once from the state `backoff`.
public enum DialTrigger: Sendable, Equatable {
    /// The machine of the app woke up.
    case wake
    /// The network path changed to "satisfied".
    case pathSatisfied
    /// The peer changed to online.
    case peerOnline
    /// The user asked for a retry.
    case userRetry
}

/// Why the last link ended.
public enum LinkEndReason: Sendable, Equatable {
    /// The dial failed. `refused` is `true` when no daemon listens (connection refused, or no socket file).
    case connectFailed(refused: Bool)
    /// The dial got no answer in the connect timeout.
    case connectTimeout
    /// No `welcome` arrived in the handshake timeout.
    case handshakeTimeout
    /// The daemon sent `reject`.
    case rejected(Reject)
    /// The daemon sent `bye`.
    case bye(Bye)
    /// No frame arrived for the dead time.
    case heartbeatTimeout
    /// The suspect check got no frame.
    case suspectTimeout
    /// The daemon broke the protocol, or the replica found a gap.
    case protocolError(String)
    /// The transport closed with no `bye`.
    case closedByPeer
    /// The machine of the app goes to sleep.
    case sleep
    /// The owner stopped the link.
    case stopped
}

/// The link status for the user interface.
public struct LinkStatus: Sendable, Equatable {
    /// The state of the link.
    public var state: LinkState
    /// The time at which the link entered the state.
    public var since: Instant
    /// The count of failed dials in sequence. It sets the backoff ceiling.
    public var attempt: Int
    /// The time of the last frame of the current link.
    public var lastFrameAt: Instant?
    /// The time of the last `pong`. It stays after the link ends, so the UI can show the age.
    public var lastPongAt: Instant?
    /// The last measured round trip of a `ping`, in ms.
    public var roundTripMs: Int64?
    /// The daemon of the last `welcome`.
    public var daemon: DaemonInfo?
    /// The feature flags that both sides gave in the last `welcome`.
    public var features: [String]
    /// Why the last link ended.
    public var lastEnd: LinkEndReason?
    /// The time of the next dial, in the state `backoff`.
    public var nextDialAt: Instant?

    /// Creates a status value.
    public init(
        state: LinkState, since: Instant, attempt: Int = 0, lastFrameAt: Instant? = nil, lastPongAt: Instant? = nil,
        roundTripMs: Int64? = nil, daemon: DaemonInfo? = nil, features: [String] = [], lastEnd: LinkEndReason? = nil,
        nextDialAt: Instant? = nil
    ) {
        self.state = state
        self.since = since
        self.attempt = attempt
        self.lastFrameAt = lastFrameAt
        self.lastPongAt = lastPongAt
        self.roundTripMs = roundTripMs
        self.daemon = daemon
        self.features = features
        self.lastEnd = lastEnd
        self.nextDialAt = nextDialAt
    }

    /// The age of the last `pong` in ms, or `nil` when no `pong` arrived yet.
    public func pongAge(now: Instant) -> Int64? {
        lastPongAt.map { max(0, now - $0) }
    }

    /// `true` when the app can create a command: only in the state `live`.
    public var canCommand: Bool { state == .live }
}

/// The local name of one stream of a `ClientSession`. It stays the same when the link drops and returns.
public struct StreamHandle: Hashable, Sendable, CustomStringConvertible {
    /// The number of the handle. It is unique in one session.
    public let rawValue: UInt64

    /// Creates a handle value.
    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public var description: String { "stream#\(rawValue)" }
}

/// What a view wants from a stream.
public struct StreamRequest: Sendable, Equatable {
    /// The kind of the stream.
    public var kind: StreamKind
    /// The entity that the stream shows.
    public var target: EntityKey
    /// The width of the view in cells.
    public var cols: Int
    /// The height of the view in cells.
    public var rows: Int
    /// `readWrite` when the view sends input.
    public var mode: StreamMode
    /// The credit window in bytes. The session lowers it to the limit of the daemon.
    public var window: Int

    /// Creates a request.
    public init(
        kind: StreamKind, target: EntityKey, cols: Int, rows: Int, mode: StreamMode = .readOnly,
        window: Int = Limits.standard.window
    ) {
        self.kind = kind
        self.target = target
        self.cols = cols
        self.rows = rows
        self.mode = mode
        self.window = window
    }
}

/// What the daemon said about an open stream.
public struct StreamInfo: Sendable, Equatable {
    /// The name of the stream instance at the daemon.
    public var stream: String
    /// `true` when the stream continues at the offset of the client, with no snapshot.
    public var resumed: Bool
    /// The size in effect.
    public var cols: Int
    /// The size in effect.
    public var rows: Int
    /// What the daemon sends first.
    public var snapshot: SnapshotKind

    /// Creates the value.
    public init(stream: String, resumed: Bool, cols: Int, rows: Int, snapshot: SnapshotKind) {
        self.stream = stream
        self.resumed = resumed
        self.cols = cols
        self.rows = rows
        self.snapshot = snapshot
    }
}

/// One event of a stream for its view. The events of one stream arrive in order.
public enum StreamEvent: Sendable, Equatable {
    /// The daemon opened the stream, the first time or after a link loss.
    case opened(StreamInfo)
    /// Clear the view. A snapshot starts.
    case reset
    /// Bytes for the view, in order. The view reports the bytes that it took, and the session grants credit from that.
    case output([UInt8])
    /// The snapshot is complete.
    case snapshotComplete
    /// The size in effect changed.
    case size(cols: Int, rows: Int)
    /// The link dropped, or the stream had a fault. The session opens the stream again.
    /// `inputMayBeLost` is `true` when input went out less than the suspect time before, or still waited.
    case interrupted(inputMayBeLost: Bool)
    /// The stream ended. The handle is not valid any more.
    case closed(StreamCloseCode)
}

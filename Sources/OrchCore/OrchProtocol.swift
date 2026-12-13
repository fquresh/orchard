/// The fixed values of orch protocol 1.
///
public enum OrchProtocol {
    /// The protocol version that this build speaks.
    public static let version = 1

    /// The oldest protocol version that this build accepts. Protocol 1 is the first, so no older one exists.
    public static let minVersion = 1

    /// The 8 bytes that each side sends first: "ORCH", 0x00, framing version 0x01, CR, LF.
    /// Reason: the NUL byte at index 4 cannot occur in an HTTP request line, so no browser request passes.
    public static let preface: [UInt8] = [0x4F, 0x52, 0x43, 0x48, 0x00, 0x01, 0x0D, 0x0A]

    /// The byte count of a frame header: `u32 length` and `u8 kind`.
    public static let frameHeaderSize = 5

    /// The default TCP port of a daemon on the tailnet.
    public static let defaultPort = 23947

    /// The feature flags of protocol 1.
    public enum Feature {
        /// Resume with deltas from a cursor.
        public static let syncDelta = "sync.delta"
        /// Streams of kind `term`.
        public static let streamTerm = "stream.term"
        /// Streams of kind `timeline`.
        public static let streamTimeline = "stream.timeline"
        /// Resume of a stream by offset after a reconnect.
        public static let streamResume = "stream.resume"
        /// `event` ops.
        public static let event = "event"
        /// Each flag that this build supports, in the order of the specification.
        public static let all = [syncDelta, streamTerm, streamTimeline, streamResume, event]
    }
}

/// The size limits of orch protocol 1.
///
/// A session takes a `Limits` value, so a test can use small numbers. `Limits.standard` holds the real ones.
public struct Limits: Sendable, Equatable {
    /// The largest control payload before `welcome`, in bytes. Reason: `hello` is small, and the peer has no session yet.
    public var maxControlBeforeWelcome = 16_384
    /// The largest control payload after `welcome`, in bytes. Reason: one entity never needs more.
    public var maxControl = 1_048_576
    /// The target size of one `sync.items` payload, in bytes.
    /// Reason: each frame counts as life, so a large sync must arrive in small frames.
    public var maxSyncItems = 65_536
    /// The largest payload of a stream frame after its 16-byte header, in bytes.
    /// Reason: it is the unit that a control frame cannot pass. It is the default frame size of HTTP/2.
    public var maxChunk = 16_384
    /// The credit window of one stream, in bytes. Reason: the measured control delay of 18 ms at this size.
    public var window = 65_536
    /// The largest count of open streams of one connection. Reason: 4 windows bound the delay of a control frame.
    public var maxStreams = 4
    /// The output bytes that the daemon keeps for one stream. Reason: ttyd stops at about 1 MB of pending data.
    public var streamRing = 1_048_576
    /// The largest byte count of control frames that wait for one client.
    /// Reason: the memory for one client has a bound, and a healthy client reads control frames in milliseconds.
    public var controlQueue = 4_194_304
    /// The largest count of clients of one daemon. Reason: one app is normal; a second Mac and a debug tool fit.
    public var maxClients = 4
    /// The largest count of connections with no `welcome` yet. Reason: 4 times the client limit.
    public var maxPendingHandshakes = 16
    /// The largest count of connections of denied peers that wait for their `hello`, so that each one can get `reject`.
    /// They do not count for `maxPendingHandshakes`, so a denied peer never takes the slot of an allowed peer.
    /// Reason: one misconfigured Mac tries again a few times; more denied peers are closed with no `reject`.
    public var maxDeniedHandshakes = 4
    /// The largest count of entries in the command dedup table. Reason: a human cannot fill it in 10 minutes.
    public var dedupEntries = 4_096
    /// The largest count of commands of one client that run at the same time. More get `rejected` / `too_many_running`.
    /// Reason: a human starts few commands at once; 16 cover a burst of clicks over many agents.
    public var maxRunningCommandsPerClient = 16
    /// The largest count of commands of all clients that run at the same time. More get `rejected` / `too_many_running`.
    /// Reason: an action can start a process (git, claude); twice the limit of one client keeps the machine responsive.
    public var maxRunningCommands = 32
    /// The count of tombstones that the store keeps. Reason: it sets how far back a delta resume can go.
    public var tombstones = 4_096
    /// The count of `event` ops that the store keeps. Reason: events are rare hints.
    public var eventRing = 1_024
    /// The input bytes that can wait for one stream on the client. Reason: one window; a larger paste must be a command.
    public var maxPendingInput = 65_536
    /// The largest count of commands that wait for a final result on one client.
    /// Reason: a human starts few commands; the bound stops a loop in the app from filling the memory.
    public var maxPendingCommands = 256
    /// The largest `max_control` and `max_chunk` that a client accepts from a `welcome`.
    /// Reason: a later daemon can raise its limits, but one frame must never hold more than 16 MiB of memory.
    public var maxFrameCeiling = 16_777_216
    /// The count of faults of one stream after which the client stops to open it again.
    /// Reason: a fault is a bug of the daemon; three tries separate a rare fault from a constant one.
    public var maxStreamFaults = 3

    /// Creates the limits of protocol 1.
    public init() {}

    /// The limits of protocol 1.
    public static let standard = Limits()
}

/// The time values of orch protocol 1, in milliseconds.
///
/// A session takes a `Timing` value, so a test can use small numbers. `Timing.standard` holds the real ones.
public struct Timing: Sendable, Equatable {
    /// The time between two `ping` messages. Reason: it also keeps the Tailscale session active.
    public var pingInterval: Int64 = 5_000
    /// The silence after which the link is stale. Reason: two missed pings; one lost ping must not flip the UI.
    public var staleAfter: Int64 = 10_000
    /// The silence after which a side closes the link. Reason: three missed pings.
    public var deadAfter: Int64 = 15_000
    /// The longest wait for a connection. Reason: a SYN to a sleeping peer gets no answer.
    public var connectTimeout: Int64 = 5_000
    /// The longest wait from a ready connection to `welcome`. Reason: a stopped daemon accepts and stays silent.
    public var handshakeTimeout: Int64 = 5_000
    /// The longest wait for the `hello` of a denied peer. After it, the daemon closes the connection with no `reject`.
    /// Reason: an honest client sends `hello` in its first round trip, well under 1 s on the tailnet.
    public var deniedHandshakeTimeout: Int64 = 1_000
    /// The wait of a suspect check. Reason: 4 times the DERP round trip.
    public var suspectTimeout: Int64 = 2_000
    /// The wait for `cmd.ack` before a suspect check starts. Reason: 6 times the DERP round trip.
    public var commandAckTimeout: Int64 = 3_000
    /// The first backoff ceiling. Reason: one client for each daemon, so no herd exists.
    public var backoffBase: Int64 = 500
    /// The largest backoff ceiling. Reason: launchd starts a crashed job again after 10 s at most.
    public var backoffCap: Int64 = 10_000
    /// The time in `live` after which the attempt counter resets. Reason: a daemon that accepts and drops must not cause a fast loop.
    public var liveReset: Int64 = 10_000
    /// The redial delay when no fast change can occur: after a `reject`, and when each attempt of the refusal window was refused.
    public var slowCadence: Int64 = 60_000
    /// The time of refused attempts after which the slow cadence starts. Reason: 3 times the launchd restart delay.
    public var refusalWindow: Int64 = 30_000
    /// The shortest time between two triggered dials of one link. Reason: a path that flaps must not cause a dial storm.
    public var triggerDebounce: Int64 = 1_000
    /// The largest age of a command that the daemon accepts. Reason: twice the dead threshold; an older click is stale.
    public var commandMaxAge: Int64 = 30_000
    /// The longest run time of an action. Reason: the result must arrive before the client asks again at 30 s.
    public var actionTimeout: Int64 = 25_000
    /// The wait of the client for `cmd.result` before it sends the command again as a query.
    public var resultWait: Int64 = 30_000
    /// The wait after the query before the command ends as `indeterminate`. Reason: 10 times the DERP round trip.
    public var resultQueryWait: Int64 = 5_000
    /// The life of a dedup entry after its result, and of an `indeterminate` command on the client. Reason: 20 times the command age.
    public var dedupLife: Int64 = 600_000
    /// The time that the daemon holds a stream after its client disconnected. Reason: twice the dead threshold.
    public var streamLinger: Int64 = 30_000
    /// The longest wait for the last frames of a connection that closes. Reason: a `bye` is small; a slow peer must not hold the slot.
    public var closeFlush: Int64 = 1_000
    /// The smallest `ping_ms` that a client accepts from a `welcome`.
    /// Reason: a smaller value of a faulty daemon makes the client send pings in a loop.
    public var minPingInterval: Int64 = 10

    /// Creates the time values of protocol 1.
    public init() {}

    /// The time values of protocol 1.
    public static let standard = Timing()
}

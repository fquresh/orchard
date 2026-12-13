// The enums of the control messages. Each one is open: an unknown string decodes to `unrecognized`.

/// The mode of a sync.
public enum SyncMode: WireEnum {
    /// One `put` for each entity. The client replaces its store at `sync.end`.
    case snapshot
    /// The changes after the cursor of the client.
    case delta
    case unrecognized(String)

    public static let knownCases: [SyncMode] = [.snapshot, .delta]
    public var wireValue: String {
        switch self {
        case .snapshot: return "snapshot"
        case .delta: return "delta"
        case .unrecognized(let text): return text
        }
    }
}

/// The reason of a `reject`.
public enum RejectCode: WireEnum {
    /// No common protocol version.
    case version
    /// The node is not allowed.
    case forbidden
    /// The daemon has its largest count of clients.
    case busy
    /// The daemon starts. Try again with backoff.
    case notReady
    case unrecognized(String)

    public static let knownCases: [RejectCode] = [.version, .forbidden, .busy, .notReady]
    public var wireValue: String {
        switch self {
        case .version: return "version"
        case .forbidden: return "forbidden"
        case .busy: return "busy"
        case .notReady: return "not_ready"
        case .unrecognized(let text): return text
        }
    }
}

/// How the peer reached the daemon.
public enum PeerVia: WireEnum {
    /// A TCP connection on the tailnet address.
    case tailnet
    /// The local unix socket.
    case unix
    case unrecognized(String)

    public static let knownCases: [PeerVia] = [.tailnet, .unix]
    public var wireValue: String {
        switch self {
        case .tailnet: return "tailnet"
        case .unix: return "unix"
        case .unrecognized(let text): return text
        }
    }
}

/// The final state of a command.
public enum CommandStatus: WireEnum {
    /// The daemon did it, exactly one time.
    case ok
    /// The daemon tried and got an error. The action ran one time, maybe in part.
    case failed
    /// The daemon did not try. The action never ran.
    case rejected
    /// Only the client sets it. The result is unknown: the action ran zero or one time.
    case indeterminate
    case unrecognized(String)

    public static let knownCases: [CommandStatus] = [.ok, .failed, .rejected, .indeterminate]
    public var wireValue: String {
        switch self {
        case .ok: return "ok"
        case .failed: return "failed"
        case .rejected: return "rejected"
        case .indeterminate: return "indeterminate"
        case .unrecognized(let text): return text
        }
    }
}

/// The `code` strings of a `cmd.result` that the protocol itself defines. An adapter can add codes for `failed`.
public enum CommandCode {
    /// The command names another daemon run.
    public static let staleEpoch = "stale_epoch"
    /// The command is older than the age limit.
    public static let expired = "expired"
    /// The precondition does not hold. `detail.rev` gives the current `rev`, or `null` when the entity is absent.
    public static let preconditionFailed = "precondition_failed"
    /// The peer must not run this action.
    public static let forbidden = "forbidden"
    /// The target does not exist.
    public static let unknownTarget = "unknown_target"
    /// The daemon does not know the action.
    public static let unknownAction = "unknown_action"
    /// The arguments are not valid for the action.
    public static let badArgs = "bad_args"
    /// The dedup table is full of commands that run.
    public static let busy = "busy"
    /// The sender, or all clients together, have the most commands that can run at one time. Try again later.
    public static let tooManyRunning = "too_many_running"
    /// The action did not end in the action timeout. Status `failed`.
    public static let timeout = "timeout"
    /// The client gave up the wait after a link loss or a timeout. Status `indeterminate`, set by the client only.
    public static let noResult = "no_result"
    /// The daemon restarted before the result arrived. Status `indeterminate`, set by the client only.
    public static let daemonRestarted = "daemon_restarted"
}

/// The kind of a stream.
public enum StreamKind: WireEnum {
    /// Terminal bytes of a pane or a PTY.
    case term
    /// One JSON line for each transcript event.
    case timeline
    case unrecognized(String)

    public static let knownCases: [StreamKind] = [.term, .timeline]
    public var wireValue: String {
        switch self {
        case .term: return "term"
        case .timeline: return "timeline"
        case .unrecognized(let text): return text
        }
    }
}

/// The access mode of a stream.
public enum StreamMode: WireEnum {
    /// Output only. The daemon drops input.
    case readOnly
    /// Output and input.
    case readWrite
    case unrecognized(String)

    public static let knownCases: [StreamMode] = [.readOnly, .readWrite]
    public var wireValue: String {
        switch self {
        case .readOnly: return "ro"
        case .readWrite: return "rw"
        case .unrecognized(let text): return text
        }
    }
}

/// What the daemon sends first on a stream.
public enum SnapshotKind: WireEnum {
    /// The current screen as escape sequences.
    case screen
    /// The newest raw bytes, one window at most. The picture can be wrong until the next full redraw.
    case tail
    /// Nothing. `DATA` starts at the current offset.
    case none
    case unrecognized(String)

    public static let knownCases: [SnapshotKind] = [.screen, .tail, .none]
    public var wireValue: String {
        switch self {
        case .screen: return "screen"
        case .tail: return "tail"
        case .none: return "none"
        case .unrecognized(let text): return text
        }
    }
}

/// The reason of a `stream.closed`.
public enum StreamCloseCode: WireEnum {
    /// The client asked for it, or the stream ended in the normal way.
    case closed
    /// The target does not exist any more.
    case targetGone
    /// A limit of the connection does not allow the stream.
    case limit
    /// The peer must not open this stream.
    case forbidden
    /// Each other fault.
    case error
    case unrecognized(String)

    public static let knownCases: [StreamCloseCode] = [.closed, .targetGone, .limit, .forbidden, .error]
    public var wireValue: String {
        switch self {
        case .closed: return "closed"
        case .targetGone: return "target_gone"
        case .limit: return "limit"
        case .forbidden: return "forbidden"
        case .error: return "error"
        case .unrecognized(let text): return text
        }
    }
}

/// The code of an `error` message. Such a fault does not end the link.
public enum ErrorCode: WireEnum {
    /// A message names a stream that was never open on this connection.
    case unknownStream
    /// A known message has a field that is missing or has the wrong type.
    case badMessage
    /// A message breaks a limit that does not end the link.
    case limit
    case unrecognized(String)

    public static let knownCases: [ErrorCode] = [.unknownStream, .badMessage, .limit]
    public var wireValue: String {
        switch self {
        case .unknownStream: return "unknown_stream"
        case .badMessage: return "bad_message"
        case .limit: return "limit"
        case .unrecognized(let text): return text
        }
    }
}

/// The reason of a `bye`. The side that sends it closes the link.
public enum ByeCode: WireEnum {
    /// The machine of the client goes to sleep.
    case sleep
    /// The daemon stops, for example for an update. The client dials again at once.
    case shutdown
    /// A new connection with the same `client.instance` took the place of this one.
    case replaced
    /// The peer broke a rule of the protocol.
    case protocolError
    /// No frame arrived for `dead_ms`.
    case heartbeatTimeout
    /// Tailscale is not usable, so the daemon fails closed.
    case tailscaleDown
    /// The control queue of the client is above its limit.
    case slowConsumer
    case unrecognized(String)

    public static let knownCases: [ByeCode] = [
        .sleep, .shutdown, .replaced, .protocolError, .heartbeatTimeout, .tailscaleDown, .slowConsumer,
    ]
    public var wireValue: String {
        switch self {
        case .sleep: return "sleep"
        case .shutdown: return "shutdown"
        case .replaced: return "replaced"
        case .protocolError: return "protocol_error"
        case .heartbeatTimeout: return "heartbeat_timeout"
        case .tailscaleDown: return "tailscale_down"
        case .slowConsumer: return "slow_consumer"
        case .unrecognized(let text): return text
        }
    }
}

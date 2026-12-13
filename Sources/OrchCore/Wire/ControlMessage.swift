// Each control frame is one JSON object with a string field `t`.
// A decoder ignores each unknown field. An absent field and `null` mean the same.

/// A range of protocol versions.
public struct ProtoRange: Sendable, Equatable {
    /// The oldest version.
    public var min: Int
    /// The newest version.
    public var max: Int

    /// Creates a range.
    public init(min: Int, max: Int) {
        self.min = min
        self.max = max
    }

    /// The range that this build speaks.
    public static let current = ProtoRange(min: OrchProtocol.minVersion, max: OrchProtocol.version)

    init(_ reader: ObjectReader) throws(MessageError) {
        min = try reader.int("min", in: 0...1_000_000)
        max = try reader.int("max", in: 0...1_000_000)
    }

    var json: JSONValue { .object(["min": .int(Int64(min)), "max": .int(Int64(max))]) }
}

/// Who the client is. For logs, and to replace an old connection of the same app process.
public struct ClientInfo: Sendable, Equatable {
    /// The program name, for example `orch-app`.
    public var name: String
    /// The build version.
    public var version: String
    /// One value for each start of the client process. A new connection with the same value replaces the old one.
    public var instance: String

    /// Creates the value.
    public init(name: String, version: String, instance: String) {
        self.name = name
        self.version = version
        self.instance = instance
    }
}

/// `hello`, client to daemon: the first frame of a connection.
public struct Hello: Sendable, Equatable {
    /// The protocol versions that the client speaks.
    public var proto: ProtoRange
    /// The feature flags that the client supports.
    public var features: [String]
    /// Who the client is.
    public var client: ClientInfo
    /// The cursor of the client. `nil` means: send a snapshot.
    public var resume: SyncCursor?

    /// Creates the message.
    public init(proto: ProtoRange = .current, features: [String], client: ClientInfo, resume: SyncCursor? = nil) {
        self.proto = proto
        self.features = features
        self.client = client
        self.resume = resume
    }
}

/// What the daemon says about itself in `welcome`.
public struct DaemonInfo: Sendable, Equatable {
    /// The build version.
    public var version: String
    /// Stable for the install. The app keys the machine by it.
    public var machineID: String
    /// The Tailscale `StableID` of the daemon node, or `""`.
    public var node: String
    /// New at each daemon start.
    public var epoch: String
    /// The operating system, for display.
    public var os: String
    /// The start time of the daemon, for display.
    public var startedMs: Int64

    /// Creates the value.
    public init(version: String, machineID: String, node: String = "", epoch: String, os: String, startedMs: Int64) {
        self.version = version
        self.machineID = machineID
        self.node = node
        self.epoch = epoch
        self.os = os
        self.startedMs = startedMs
    }
}

/// Who the daemon thinks the client is. For diagnosis.
public struct PeerInfo: Sendable, Equatable {
    /// The Tailscale `StableID` of the client node, or `""` for the unix socket.
    public var node: String
    /// How the client reached the daemon.
    public var via: PeerVia

    /// Creates the value.
    public init(node: String, via: PeerVia) {
        self.node = node
        self.via = via
    }

    /// A peer on the local unix socket.
    public static let unix = PeerInfo(node: "", via: .unix)
}

/// The limits that the daemon gives in `welcome`. The client must obey them.
public struct WelcomeLimits: Sendable, Equatable {
    /// The time between two pings, in ms.
    public var pingMs: Int64
    /// The silence after which a side closes the link, in ms.
    public var deadMs: Int64
    /// The largest control payload, in bytes.
    public var maxControl: Int
    /// The largest byte count of a stream frame after its header.
    public var maxChunk: Int
    /// The largest credit window of a stream, in bytes.
    public var window: Int
    /// The largest count of open streams.
    public var maxStreams: Int
    /// The largest age of a command, in ms.
    public var cmdMaxAgeMs: Int64

    /// Creates the value.
    public init(
        pingMs: Int64, deadMs: Int64, maxControl: Int, maxChunk: Int, window: Int, maxStreams: Int, cmdMaxAgeMs: Int64
    ) {
        self.pingMs = pingMs
        self.deadMs = deadMs
        self.maxControl = maxControl
        self.maxChunk = maxChunk
        self.window = window
        self.maxStreams = maxStreams
        self.cmdMaxAgeMs = cmdMaxAgeMs
    }

    /// The values that a daemon with these settings gives.
    public init(limits: Limits, timing: Timing) {
        self.init(
            pingMs: timing.pingInterval, deadMs: timing.deadAfter, maxControl: limits.maxControl,
            maxChunk: limits.maxChunk, window: limits.window, maxStreams: limits.maxStreams,
            cmdMaxAgeMs: timing.commandMaxAge)
    }
}

/// `welcome`, daemon to client: the daemon accepts the connection.
public struct Welcome: Sendable, Equatable {
    /// The version in use: `min(client.max, daemon.max)`.
    public var proto: Int
    /// The flags that both sides gave.
    public var features: [String]
    /// The daemon.
    public var daemon: DaemonInfo
    /// The client, as the daemon sees it.
    public var peer: PeerInfo
    /// The limits of this connection.
    public var limits: WelcomeLimits

    /// Creates the message.
    public init(proto: Int, features: [String], daemon: DaemonInfo, peer: PeerInfo, limits: WelcomeLimits) {
        self.proto = proto
        self.features = features
        self.daemon = daemon
        self.peer = peer
        self.limits = limits
    }
}

/// `reject`, daemon to client: the daemon refuses the connection and closes.
public struct Reject: Sendable, Equatable {
    /// Why.
    public var code: RejectCode
    /// A text for a log.
    public var msg: String
    /// With `version`: the versions that the daemon speaks.
    public var proto: ProtoRange?
    /// With `forbidden`: the node of the client.
    public var node: String?

    /// Creates the message.
    public init(code: RejectCode, msg: String = "", proto: ProtoRange? = nil, node: String? = nil) {
        self.code = code
        self.msg = msg
        self.proto = proto
        self.node = node
    }
}

/// `sync.begin`, daemon to client: a sync starts.
public struct SyncBegin: Sendable, Equatable {
    /// Snapshot or delta.
    public var mode: SyncMode
    /// The epoch of the daemon run.
    public var epoch: String
    /// Delta mode only: the cursor `seq` from which the changes start.
    public var from: UInt64?
    /// The newest `seq` of the cut.
    public var head: UInt64

    /// Creates the message.
    public init(mode: SyncMode, epoch: String, from: UInt64? = nil, head: UInt64) {
        self.mode = mode
        self.epoch = epoch
        self.from = from
        self.head = head
    }
}

/// `sync.end`, daemon to client: the sync is complete.
public struct SyncEnd: Sendable, Equatable {
    /// The same `head` as in `sync.begin`. It is the new cursor.
    public var head: UInt64
    /// `true` when the client missed events that the daemon does not hold any more.
    public var eventsLost: Bool

    /// Creates the message.
    public init(head: UInt64, eventsLost: Bool) {
        self.head = head
        self.eventsLost = eventsLost
    }
}

/// A precondition of a command: the entity must exist and have this `rev`.
public struct Precondition: Sendable, Equatable {
    /// The entity.
    public var key: EntityKey
    /// The `rev` that the client saw.
    public var rev: UInt64

    /// Creates a precondition.
    public init(key: EntityKey, rev: UInt64) {
        self.key = key
        self.rev = rev
    }
}

/// `cmd`, client to daemon: the only way to change something on a machine.
public struct Cmd: Sendable, Equatable {
    /// The idempotency key. The client makes it one time for one user action.
    public var id: String
    /// The epoch that the client saw in `welcome`.
    public var epoch: String
    /// The time since the user action, in ms. The client sets it again at each send.
    /// On the wire the field is required and not negative; a decoder rejects a `cmd` without it.
    /// It is a claim of the client: the daemon cannot check it. The epoch check is the real control.
    public var ageMs: Int64
    /// The entity that the action is for.
    public var target: EntityKey?
    /// The action name, for example `agent.approve`.
    public var action: String
    /// The arguments of the action. Always a JSON object.
    public var args: JSONValue
    /// The precondition, or `nil`.
    public var pre: Precondition?

    /// Creates the message.
    public init(
        id: String, epoch: String, ageMs: Int64, target: EntityKey?, action: String,
        args: JSONValue = .object([:]), pre: Precondition? = nil
    ) {
        self.id = id
        self.epoch = epoch
        self.ageMs = ageMs
        self.target = target
        self.action = action
        self.args = args
        self.pre = pre
    }
}

/// `cmd.ack`, daemon to client: the daemon has the command.
public struct CmdAck: Sendable, Equatable {
    /// The command.
    public var id: String
    /// `true` when the daemon saw this `id` before. Nothing runs again.
    public var dup: Bool

    /// Creates the message.
    public init(id: String, dup: Bool) {
        self.id = id
        self.dup = dup
    }
}

/// `cmd.result`, daemon to client: the final state of a command.
public struct CmdResult: Sendable, Equatable {
    /// The command.
    public var id: String
    /// `ok`, `failed` or `rejected`.
    public var status: CommandStatus
    /// A machine-readable reason. See `CommandCode`.
    public var code: String?
    /// More data about the result.
    public var detail: JSONValue?
    /// With `ok`: the `head` after the effect. The UI shows the effect when its cursor reaches it.
    public var atSeq: UInt64?

    /// Creates the message.
    public init(id: String, status: CommandStatus, code: String? = nil, detail: JSONValue? = nil, atSeq: UInt64? = nil) {
        self.id = id
        self.status = status
        self.code = code
        self.detail = detail
        self.atSeq = atSeq
    }
}

/// The position from which a client wants to continue a stream.
public struct StreamResume: Sendable, Equatable {
    /// The name of the stream instance at the daemon.
    public var stream: String
    /// The offset of the next byte that the client expects.
    public var offset: UInt64

    /// Creates the value.
    public init(stream: String, offset: UInt64) {
        self.stream = stream
        self.offset = offset
    }
}

/// `stream.open`, client to daemon.
public struct StreamOpen: Sendable, Equatable {
    /// The number of the stream in this connection. It must be larger than each earlier `sid`.
    public var sid: UInt32
    /// The kind of the stream.
    public var kind: StreamKind
    /// The entity whose output the stream carries.
    public var target: EntityKey
    /// The size of the view in columns. 0 when the view has no size.
    public var cols: Int
    /// The size of the view in rows. 0 when the view has no size.
    public var rows: Int
    /// The credit window in bytes.
    public var window: Int
    /// Read only, or read and write.
    public var mode: StreamMode
    /// The resume position, or `nil` for a new stream.
    public var resume: StreamResume?

    /// Creates the message.
    public init(
        sid: UInt32, kind: StreamKind, target: EntityKey, cols: Int, rows: Int, window: Int, mode: StreamMode,
        resume: StreamResume? = nil
    ) {
        self.sid = sid
        self.kind = kind
        self.target = target
        self.cols = cols
        self.rows = rows
        self.window = window
        self.mode = mode
        self.resume = resume
    }
}

/// `stream.opened`, daemon to client.
public struct StreamOpened: Sendable, Equatable {
    /// The stream number of the `stream.open`.
    public var sid: UInt32
    /// The name of the stream instance. The client needs it for a resume.
    public var stream: String
    /// `true` when `DATA` continues at the resume offset with no snapshot.
    public var resumed: Bool
    /// The output offset of the stream at this moment.
    public var offset: UInt64
    /// The size in effect, in columns.
    public var cols: Int
    /// The size in effect, in rows.
    public var rows: Int
    /// What the daemon sends first.
    public var snapshot: SnapshotKind

    /// Creates the message.
    public init(
        sid: UInt32, stream: String, resumed: Bool, offset: UInt64, cols: Int, rows: Int, snapshot: SnapshotKind
    ) {
        self.sid = sid
        self.stream = stream
        self.resumed = resumed
        self.offset = offset
        self.cols = cols
        self.rows = rows
        self.snapshot = snapshot
    }
}

/// `stream.credit`, client to daemon: the view took this many bytes more.
public struct StreamCredit: Sendable, Equatable {
    /// The stream.
    public var sid: UInt32
    /// The count of new credit bytes.
    public var bytes: Int

    /// Creates the message.
    public init(sid: UInt32, bytes: Int) {
        self.sid = sid
        self.bytes = bytes
    }
}

/// The body of `stream.resize` (client to daemon) and of `stream.size` (daemon to client).
public struct StreamDimensions: Sendable, Equatable {
    /// The stream.
    public var sid: UInt32
    /// Columns.
    public var cols: Int
    /// Rows.
    public var rows: Int

    /// Creates the value.
    public init(sid: UInt32, cols: Int, rows: Int) {
        self.sid = sid
        self.cols = cols
        self.rows = rows
    }
}

/// `stream.closed`, daemon to client: the stream is closed.
public struct StreamClosed: Sendable, Equatable {
    /// The stream.
    public var sid: UInt32
    /// Why.
    public var code: StreamCloseCode

    /// Creates the message.
    public init(sid: UInt32, code: StreamCloseCode) {
        self.sid = sid
        self.code = code
    }
}

/// `error`, both directions: a fault that does not end the link.
public struct ErrorMessage: Sendable, Equatable {
    /// The class of the fault.
    public var code: ErrorCode
    /// A text for a log.
    public var msg: String
    /// What the fault is about, for example `{"sid": 9}` or `{"id": "<command id>"}`.
    public var ref: JSONValue?

    /// Creates the message.
    public init(code: ErrorCode, msg: String = "", ref: JSONValue? = nil) {
        self.code = code
        self.msg = msg
        self.ref = ref
    }
}

/// `bye`, both directions: the sender closes the link. The other side does not answer.
public struct Bye: Sendable, Equatable {
    /// Why.
    public var code: ByeCode
    /// A text for a log.
    public var msg: String

    /// Creates the message.
    public init(code: ByeCode, msg: String = "") {
        self.code = code
        self.msg = msg
    }
}

/// One control message.
public enum ControlMessage: Sendable, Equatable {
    case hello(Hello)
    case welcome(Welcome)
    case reject(Reject)
    case syncBegin(SyncBegin)
    /// `sync.items`: a part of the ops of a sync.
    case syncItems([Op])
    case syncEnd(SyncEnd)
    /// `delta`: live ops. One frame is one transaction.
    case delta([Op])
    case cmd(Cmd)
    case cmdAck(CmdAck)
    case cmdResult(CmdResult)
    case streamOpen(StreamOpen)
    case streamOpened(StreamOpened)
    case streamCredit(StreamCredit)
    case streamResize(StreamDimensions)
    case streamSize(StreamDimensions)
    /// `stream.close`, client to daemon, with the `sid`.
    case streamClose(sid: UInt32)
    case streamClosed(StreamClosed)
    /// `ping`, client to daemon, with the counter `n`.
    case ping(n: UInt64)
    /// `pong`, daemon to client: the `n` of the ping and the newest `seq` of the daemon.
    case pong(n: UInt64, head: UInt64)
    case error(ErrorMessage)
    case bye(Bye)
    /// A message with a `t` that this build does not know. The receiver ignores it.
    case unrecognized(type: String, body: JSONValue)

    /// The value of the field `t`.
    public var type: String {
        switch self {
        case .hello: return "hello"
        case .welcome: return "welcome"
        case .reject: return "reject"
        case .syncBegin: return "sync.begin"
        case .syncItems: return "sync.items"
        case .syncEnd: return "sync.end"
        case .delta: return "delta"
        case .cmd: return "cmd"
        case .cmdAck: return "cmd.ack"
        case .cmdResult: return "cmd.result"
        case .streamOpen: return "stream.open"
        case .streamOpened: return "stream.opened"
        case .streamCredit: return "stream.credit"
        case .streamResize: return "stream.resize"
        case .streamSize: return "stream.size"
        case .streamClose: return "stream.close"
        case .streamClosed: return "stream.closed"
        case .ping: return "ping"
        case .pong: return "pong"
        case .error: return "error"
        case .bye: return "bye"
        case .unrecognized(let type, _): return type
        }
    }
}

/// Why a control payload is not a message.
public enum ControlDecodeError: Error, Equatable, Sendable {
    /// The payload is not one JSON object with a string field `t`. This is a protocol error.
    case malformed(String)
    /// A known message has a bad field. The `type` and, when possible, the reference of the message are known.
    case badMessage(MessageError)
}

// The largest terminal size that a message can carry. Reason: a `u16` holds it, as in `struct winsize`.
private let dimensionRange: ClosedRange<Int64> = 0...65_535
// The largest window or credit that a message can carry. Reason: 2^31 - 1, the largest window of HTTP/2.
private let creditRange: ClosedRange<Int64> = 0...2_147_483_647

extension ControlMessage {
    /// Decodes the payload of a control frame.
    public static func decode(payload: [UInt8]) throws(ControlDecodeError) -> ControlMessage {
        let json: JSONValue
        do {
            json = try JSONValue.parse(payload)
        } catch {
            throw .malformed(error.description)
        }
        return try ControlMessage(json: json)
    }

    /// Decodes a message from its JSON object.
    public init(json: JSONValue) throws(ControlDecodeError) {
        guard case .object(let members) = json else { throw .malformed("the payload is not a JSON object") }
        guard let type = members["t"]?.stringValue else { throw .malformed("the field 't' is missing") }
        let reader = ObjectReader(type: type, members: members)
        do {
            self = try ControlMessage.decodeKnown(type: type, reader: reader, json: json)
        } catch {
            throw .badMessage(error)
        }
    }

    private static func decodeKnown(type: String, reader r: ObjectReader, json: JSONValue) throws(MessageError)
        -> ControlMessage
    {
        switch type {
        case "hello":
            let client = try r.object("client")
            var resume: SyncCursor?
            if let cursor = try r.optionalObject("resume") {
                resume = SyncCursor(epoch: try cursor.string("epoch"), seq: try cursor.uint("seq"))
            }
            return .hello(
                Hello(
                    proto: try ProtoRange(try r.object("proto")), features: try r.strings("features"),
                    client: ClientInfo(
                        name: try client.string("name", default: ""), version: try client.string("version", default: ""),
                        instance: try client.string("instance")),
                    resume: resume))
        case "welcome":
            let daemon = try r.object("daemon")
            let peer = try r.optionalObject("peer")
            let limits = try r.object("limits")
            return .welcome(
                Welcome(
                    proto: try r.int("proto", in: 0...1_000_000), features: try r.strings("features"),
                    daemon: DaemonInfo(
                        version: try daemon.string("version", default: ""),
                        machineID: try daemon.string("machine_id"), node: try daemon.string("node", default: ""),
                        epoch: try daemon.string("epoch"), os: try daemon.string("os", default: ""),
                        startedMs: try daemon.optionalInt("started_ms") ?? 0),
                    peer: PeerInfo(
                        node: try peer?.string("node", default: "") ?? "",
                        via: try peer?.optionalEnum("via") ?? .unrecognized("")),
                    limits: WelcomeLimits(
                        pingMs: Int64(try limits.int("ping_ms", in: 1...3_600_000)),
                        deadMs: Int64(try limits.int("dead_ms", in: 1...3_600_000)),
                        maxControl: try limits.int("max_control", in: 1...creditRange.upperBound),
                        maxChunk: try limits.int("max_chunk", in: 1...creditRange.upperBound),
                        window: try limits.int("window", in: 1...creditRange.upperBound),
                        maxStreams: try limits.int("max_streams", in: 0...65_535),
                        cmdMaxAgeMs: Int64(try limits.int("cmd_max_age_ms", in: 0...3_600_000)))))
        case "reject":
            var proto: ProtoRange?
            if let range = try r.optionalObject("proto") { proto = try ProtoRange(range) }
            return .reject(
                Reject(
                    code: try r.wireEnum("code"), msg: try r.string("msg", default: ""), proto: proto,
                    node: try r.optionalString("node")))
        case "sync.begin":
            return .syncBegin(
                SyncBegin(
                    mode: try r.wireEnum("mode"), epoch: try r.string("epoch"), from: try r.optionalUInt("from"),
                    head: try r.uint("head")))
        case "sync.items":
            return .syncItems(try decodeOps(r))
        case "sync.end":
            return .syncEnd(SyncEnd(head: try r.uint("head"), eventsLost: try r.bool("events_lost", default: false)))
        case "delta":
            return .delta(try decodeOps(r))
        case "cmd":
            var pre: Precondition?
            if let object = try r.optionalObject("pre") {
                pre = Precondition(
                    key: EntityKey(kind: try object.string("kind"), id: try object.string("id")),
                    rev: try object.uint("rev"))
            }
            let args = try r.optionalObject("args")
            return .cmd(
                Cmd(
                    id: try r.string("id"), epoch: try r.string("epoch"), ageMs: Int64(try r.int("age_ms", in: 0...Int64.max)),
                    target: try r.optionalKey("target"), action: try r.string("action"),
                    args: .object(args?.members ?? [:]), pre: pre))
        case "cmd.ack":
            return .cmdAck(CmdAck(id: try r.string("id"), dup: try r.bool("dup", default: false)))
        case "cmd.result":
            return .cmdResult(
                CmdResult(
                    id: try r.string("id"), status: try r.wireEnum("status"), code: try r.optionalString("code"),
                    detail: r.value("detail"), atSeq: try r.optionalUInt("at_seq")))
        case "stream.open":
            guard let target = try r.optionalKey("target") else { throw r.fail("target", "is missing") }
            var resume: StreamResume?
            if let object = try r.optionalObject("resume") {
                resume = StreamResume(stream: try object.string("stream"), offset: try object.uint("offset"))
            }
            return .streamOpen(
                StreamOpen(
                    sid: try r.uint32("sid"), kind: try r.wireEnum("kind"), target: target,
                    cols: try r.optionalInt("cols", in: dimensionRange) ?? 0,
                    rows: try r.optionalInt("rows", in: dimensionRange) ?? 0,
                    window: try r.int("window", in: creditRange), mode: try r.optionalEnum("mode") ?? .readOnly,
                    resume: resume))
        case "stream.opened":
            return .streamOpened(
                StreamOpened(
                    sid: try r.uint32("sid"), stream: try r.string("stream"),
                    resumed: try r.bool("resumed", default: false), offset: try r.uint("offset"),
                    cols: try r.optionalInt("cols", in: dimensionRange) ?? 0,
                    rows: try r.optionalInt("rows", in: dimensionRange) ?? 0,
                    snapshot: try r.optionalEnum("snapshot") ?? SnapshotKind.none))
        case "stream.credit":
            return .streamCredit(StreamCredit(sid: try r.uint32("sid"), bytes: try r.int("bytes", in: creditRange)))
        case "stream.resize":
            return .streamResize(try decodeDimensions(r))
        case "stream.size":
            return .streamSize(try decodeDimensions(r))
        case "stream.close":
            return .streamClose(sid: try r.uint32("sid"))
        case "stream.closed":
            return .streamClosed(StreamClosed(sid: try r.uint32("sid"), code: try r.wireEnum("code")))
        case "ping":
            return .ping(n: try r.uint("n"))
        case "pong":
            return .pong(n: try r.uint("n"), head: try r.uint("head"))
        case "error":
            return .error(
                ErrorMessage(code: try r.wireEnum("code"), msg: try r.string("msg", default: ""), ref: r.value("ref")))
        case "bye":
            return .bye(Bye(code: try r.wireEnum("code"), msg: try r.string("msg", default: "")))
        default:
            return .unrecognized(type: type, body: json)
        }
    }

    private static func decodeOps(_ reader: ObjectReader) throws(MessageError) -> [Op] {
        let elements = try reader.array("ops")
        var ops: [Op] = []
        ops.reserveCapacity(elements.count)
        for element in elements {
            do {
                ops.append(try Op(json: element))
            } catch {
                throw reader.fail("ops", "has a bad op: \(error.field) \(error.problem)")
            }
        }
        return ops
    }

    private static func decodeDimensions(_ r: ObjectReader) throws(MessageError) -> StreamDimensions {
        StreamDimensions(
            sid: try r.uint32("sid"), cols: try r.int("cols", in: dimensionRange),
            rows: try r.int("rows", in: dimensionRange))
    }

    /// The JSON object of the message.
    public var json: JSONValue {
        var w = ObjectWriter()
        w.set("t", type)
        switch self {
        case .hello(let m):
            w.set("proto", m.proto.json)
            w.set("features", m.features)
            w.set(
                "client",
                JSONValue.object([
                    "name": .string(m.client.name), "version": .string(m.client.version),
                    "instance": .string(m.client.instance),
                ]))
            if let resume = m.resume {
                w.set("resume", JSONValue.object(["epoch": .string(resume.epoch), "seq": .int(Int64(clamping: resume.seq))]))
            }
        case .welcome(let m):
            w.set("proto", m.proto)
            w.set("features", m.features)
            w.set(
                "daemon",
                JSONValue.object([
                    "version": .string(m.daemon.version), "machine_id": .string(m.daemon.machineID),
                    "node": .string(m.daemon.node), "epoch": .string(m.daemon.epoch), "os": .string(m.daemon.os),
                    "started_ms": .int(m.daemon.startedMs),
                ]))
            w.set("peer", JSONValue.object(["node": .string(m.peer.node), "via": .string(m.peer.via.wireValue)]))
            w.set(
                "limits",
                JSONValue.object([
                    "ping_ms": .int(m.limits.pingMs), "dead_ms": .int(m.limits.deadMs),
                    "max_control": .int(Int64(m.limits.maxControl)), "max_chunk": .int(Int64(m.limits.maxChunk)),
                    "window": .int(Int64(m.limits.window)), "max_streams": .int(Int64(m.limits.maxStreams)),
                    "cmd_max_age_ms": .int(m.limits.cmdMaxAgeMs),
                ]))
        case .reject(let m):
            w.set("code", m.code)
            w.set("msg", m.msg)
            w.set("proto", m.proto?.json)
            w.set("node", m.node)
        case .syncBegin(let m):
            w.set("mode", m.mode)
            w.set("epoch", m.epoch)
            w.set("from", m.from)
            w.set("head", m.head)
        case .syncItems(let ops), .delta(let ops):
            w.set("ops", JSONValue.array(ops.map(\.json)))
        case .syncEnd(let m):
            w.set("head", m.head)
            w.set("events_lost", m.eventsLost)
        case .cmd(let m):
            w.set("id", m.id)
            w.set("epoch", m.epoch)
            w.set("age_ms", m.ageMs)
            w.set("target", m.target)
            w.set("action", m.action)
            w.set("args", m.args)
            if let pre = m.pre {
                w.set(
                    "pre",
                    JSONValue.object([
                        "kind": .string(pre.key.kind), "id": .string(pre.key.id), "rev": .int(Int64(clamping: pre.rev)),
                    ]))
            }
        case .cmdAck(let m):
            w.set("id", m.id)
            w.set("dup", m.dup)
        case .cmdResult(let m):
            w.set("id", m.id)
            w.set("status", m.status)
            w.set("code", m.code)
            w.set("detail", m.detail)
            w.set("at_seq", m.atSeq)
        case .streamOpen(let m):
            w.set("sid", m.sid)
            w.set("kind", m.kind)
            w.set("target", m.target)
            w.set("cols", m.cols)
            w.set("rows", m.rows)
            w.set("window", m.window)
            w.set("mode", m.mode)
            if let resume = m.resume {
                w.set(
                    "resume",
                    JSONValue.object(["stream": .string(resume.stream), "offset": .int(Int64(clamping: resume.offset))]))
            }
        case .streamOpened(let m):
            w.set("sid", m.sid)
            w.set("stream", m.stream)
            w.set("resumed", m.resumed)
            w.set("offset", m.offset)
            w.set("cols", m.cols)
            w.set("rows", m.rows)
            w.set("snapshot", m.snapshot)
        case .streamCredit(let m):
            w.set("sid", m.sid)
            w.set("bytes", m.bytes)
        case .streamResize(let m), .streamSize(let m):
            w.set("sid", m.sid)
            w.set("cols", m.cols)
            w.set("rows", m.rows)
        case .streamClose(let sid):
            w.set("sid", sid)
        case .streamClosed(let m):
            w.set("sid", m.sid)
            w.set("code", m.code)
        case .ping(let n):
            w.set("n", n)
        case .pong(let n, let head):
            w.set("n", n)
            w.set("head", head)
        case .error(let m):
            w.set("code", m.code)
            w.set("msg", m.msg)
            w.set("ref", m.ref)
        case .bye(let m):
            w.set("code", m.code)
            w.set("msg", m.msg)
        case .unrecognized(_, let body):
            return body
        }
        return w.json
    }

    /// The canonical JSON bytes of the message: the payload of its control frame.
    public func payload() -> [UInt8] {
        json.encoded()
    }

    /// The complete control frame on the wire, with the 5-byte frame header.
    public func encodedFrame() -> [UInt8] {
        let body = payload()
        var out: [UInt8] = []
        out.reserveCapacity(OrchProtocol.frameHeaderSize + body.count)
        Frame.writeHeader(kind: .control, payloadCount: body.count, into: &out)
        out.append(contentsOf: body)
        return out
    }
}

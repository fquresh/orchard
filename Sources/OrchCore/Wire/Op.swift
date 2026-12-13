/// The position of a client in the op sequence of one daemon run.
public struct SyncCursor: Hashable, Sendable, CustomStringConvertible {
    /// The epoch of the daemon run.
    public var epoch: String
    /// The `seq` of the last op that the client applied.
    public var seq: UInt64

    /// Creates a cursor.
    public init(epoch: String, seq: UInt64) {
        self.epoch = epoch
        self.seq = seq
    }

    public var description: String { "\(epoch)@\(seq)" }
}

/// One op of the state sync. Each op has a `seq`.
public enum Op: Sendable, Equatable {
    /// The whole new value of one entity. It replaces the old value.
    case put(seq: UInt64, key: EntityKey, data: JSONValue)
    /// The removal of one entity. A removal of an unknown `id` is not an error.
    case del(seq: UInt64, key: EntityKey)
    /// A hint for a notification. It never changes the state.
    case event(seq: UInt64, name: String, data: JSONValue, tsMs: Int64)
    /// An op of a kind that this build does not know. The receiver moves its cursor and does nothing else.
    case unrecognized(seq: UInt64, body: JSONValue)

    /// The sequence number of the op.
    public var seq: UInt64 {
        switch self {
        case .put(let seq, _, _), .del(let seq, _), .event(let seq, _, _, _), .unrecognized(let seq, _): return seq
        }
    }

    /// Decodes one op. The field `seq` is mandatory for each kind, also for an unknown one.
    public init(json: JSONValue) throws(MessageError) {
        let reader = try ObjectReader(type: "op", value: json)
        let name = try reader.string("op")
        let seq = try reader.uint("seq")
        switch name {
        case "put":
            let data = try reader.object("data")
            self = .put(
                seq: seq, key: EntityKey(kind: try reader.string("kind"), id: try reader.string("id")),
                data: .object(data.members))
        case "del":
            self = .del(seq: seq, key: EntityKey(kind: try reader.string("kind"), id: try reader.string("id")))
        case "event":
            self = .event(
                seq: seq, name: try reader.string("name"), data: reader.value("data") ?? .object([:]),
                tsMs: try reader.optionalInt("ts_ms") ?? 0)
        default:
            self = .unrecognized(seq: seq, body: json)
        }
    }

    /// The JSON form of the op.
    public var json: JSONValue {
        switch self {
        case .put(let seq, let key, let data):
            return .object([
                "op": "put", "seq": .int(Int64(clamping: seq)), "kind": .string(key.kind), "id": .string(key.id),
                "data": data,
            ])
        case .del(let seq, let key):
            return .object([
                "op": "del", "seq": .int(Int64(clamping: seq)), "kind": .string(key.kind), "id": .string(key.id),
            ])
        case .event(let seq, let name, let data, let tsMs):
            return .object([
                "op": "event", "seq": .int(Int64(clamping: seq)), "name": .string(name), "data": data,
                "ts_ms": .int(tsMs),
            ])
        case .unrecognized(_, let body):
            return body
        }
    }
}

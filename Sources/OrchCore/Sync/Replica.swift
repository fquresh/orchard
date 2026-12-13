/// A fault in the sync messages of a daemon. Each one is a gap in the sense of the specification:
/// the client sends `bye` with `protocol_error`, closes, drops its cursor and connects again with no resume.
public enum SyncError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A message is not legal in the current phase, for example `delta` during a sync.
    case unexpected(String)
    /// A field of `sync.begin` or `sync.end` does not match the state of the client.
    case mismatch(String)
    /// An op of a sync has a `seq` that is not larger than the one before, or that is above `head`.
    case order(previous: UInt64, got: UInt64, head: UInt64)
    /// A live op, or a `pong`, does not continue the cursor.
    case gap(expected: UInt64, got: UInt64)
    /// The daemon sent more than the client accepts.
    case limit(String)

    public var description: String {
        switch self {
        case .unexpected(let text): return "unexpected: \(text)"
        case .mismatch(let text): return "mismatch: \(text)"
        case .order(let previous, let got, let head): return "sync op seq \(got) after \(previous) with head \(head)"
        case .gap(let expected, let got): return "gap: expected seq \(expected), got \(got)"
        case .limit(let text): return "limit: \(text)"
        }
    }
}

/// One change of the replica.
public enum EntityChange: Sendable, Equatable {
    /// The entity is new or has a new value.
    case put(Entity)
    /// The entity is gone.
    case removed(EntityKey)

    /// The key of the entity.
    public var key: EntityKey {
        switch self {
        case .put(let entity): return entity.key
        case .removed(let key): return key
        }
    }
}

/// An `event` op that arrived: a hint for a notification.
public struct ReplicaEvent: Sendable, Equatable {
    /// The `seq` of the op.
    public var seq: UInt64
    /// The event name, for example `agent.turn_done`.
    public var name: String
    /// The data of the event.
    public var data: JSONValue
    /// The time of the event at the daemon.
    public var tsMs: Int64
}

/// One transaction of the replica: the result of a complete sync or of one `delta` frame.
public struct ReplicaUpdate: Sendable, Equatable {
    /// Why the replica changed.
    public enum Cause: Sendable, Equatable {
        /// A snapshot replaced the whole store. `changes` holds the difference to the old store.
        case snapshot
        /// A delta sync: after a reconnect, or for a live batch that is larger than one control frame.
        case resume
        /// One live `delta` frame.
        case live
    }

    /// Why the replica changed.
    public var cause: Cause
    /// The entities that changed, in the order of the ops. Each key occurs one time.
    public var changes: [EntityChange]
    /// The events of the transaction.
    public var events: [ReplicaEvent]
    /// `true` when the client missed events. The app then shows a summary and no single notifications.
    public var eventsLost: Bool
    /// The cursor after the transaction.
    public var cursor: SyncCursor
}

/// The client copy of the state of one daemon.
///
/// It is a value type with no I/O. A copy is one consistent view for the UI.
/// It applies a snapshot or a delta sync as one transaction at `sync.end`, and each `delta` frame as one transaction.
/// It checks each sequence rule of the specification and reports a break as `SyncError`.
public struct Replica: Sendable {
    /// The cursor: the epoch and the `seq` of the last op that the replica applied. `nil` before the first sync.
    public private(set) var cursor: SyncCursor?
    private var store: [EntityKey: Entity] = [:]
    private var pending: PendingSync?
    private let maxEntities: Int

    private struct PendingSync {
        var begin: SyncBegin
        var lastSeq: UInt64
        var ops: [Op] = []
    }

    /// The largest count of entities and of ops of one sync that a replica accepts.
    /// Reason: the daemon is untrusted; a fleet of 4 machines holds some hundred entities.
    public static let defaultMaxEntities = 65_536

    /// Creates an empty replica.
    public init(maxEntities: Int = Replica.defaultMaxEntities) {
        self.maxEntities = maxEntities
    }

    /// The count of entities.
    public var count: Int { store.count }

    /// `true` between `sync.begin` and `sync.end`.
    public var isSyncing: Bool { pending != nil }

    /// The entity with this key, or `nil`.
    public func entity(_ key: EntityKey) -> Entity? {
        store[key]
    }

    /// The entity with this kind and `id`, or `nil`.
    public func entity(kind: String, id: String) -> Entity? {
        store[EntityKey(kind: kind, id: id)]
    }

    /// Each entity, in the order of the keys.
    public var allEntities: [Entity] {
        store.values.sorted { $0.key < $1.key }
    }

    /// Each entity of one kind, in the order of the `id` values.
    public func entities(ofKind kind: String) -> [Entity] {
        store.values.filter { $0.key.kind == kind }.sorted { $0.key < $1.key }
    }

    /// The typed records of one kind, in the order of the `id` values.
    /// An entity whose data does not decode is not in the result.
    public func records<Record: EntityRecord>(_ type: Record.Type = Record.self) -> [(id: String, rev: UInt64, record: Record)] {
        entities(ofKind: Record.kind).compactMap { entity in
            guard let record = try? Record(data: entity.data) else { return nil }
            return (entity.key.id, entity.rev, record)
        }
    }

    /// The typed record with this `id`, or `nil` when it is absent or does not decode.
    public func record<Record: EntityRecord>(_ type: Record.Type = Record.self, id: String) -> Record? {
        guard let entity = store[EntityKey(kind: Record.kind, id: id)] else { return nil }
        return try? Record(data: entity.data)
    }

    /// Forgets the cursor, so the next `hello` asks for a snapshot. The entities stay for the UI.
    public mutating func dropCursor() {
        cursor = nil
        pending = nil
    }

    /// Drops a sync that did not end, for example after a link loss. The store and the cursor do not change.
    public mutating func abortSync() {
        pending = nil
    }

    /// Handles `sync.begin`.
    public mutating func begin(_ message: SyncBegin) throws(SyncError) {
        guard pending == nil else { throw .unexpected("sync.begin during a sync") }
        switch message.mode {
        case .snapshot:
            pending = PendingSync(begin: message, lastSeq: 0)
        case .delta:
            guard let cursor else { throw .mismatch("delta sync with no cursor") }
            guard message.epoch == cursor.epoch else { throw .mismatch("delta sync for another epoch") }
            guard message.from == cursor.seq else { throw .mismatch("delta sync from another seq than the cursor") }
            guard message.head >= cursor.seq else { throw .mismatch("delta sync with a head below the cursor") }
            pending = PendingSync(begin: message, lastSeq: cursor.seq)
        case .unrecognized(let text):
            throw .mismatch("unknown sync mode '\(text)'")
        }
    }

    /// Handles `sync.items`. The ops wait until `sync.end`.
    public mutating func items(_ ops: [Op]) throws(SyncError) {
        guard var sync = pending else { throw .unexpected("sync.items outside a sync") }
        // Take the value out, so the array has one owner while it grows.
        pending = nil
        for op in ops {
            guard op.seq > sync.lastSeq, op.seq <= sync.begin.head else {
                throw .order(previous: sync.lastSeq, got: op.seq, head: sync.begin.head)
            }
            sync.lastSeq = op.seq
        }
        guard sync.ops.count + ops.count <= 2 * maxEntities else { throw .limit("a sync with too many ops") }
        sync.ops.append(contentsOf: ops)
        pending = sync
    }

    /// Handles `sync.end`: applies the whole sync as one transaction and sets the cursor.
    public mutating func end(_ message: SyncEnd) throws(SyncError) -> ReplicaUpdate {
        guard let sync = pending else { throw .unexpected("sync.end outside a sync") }
        guard message.head == sync.begin.head else { throw .mismatch("sync.end with another head than sync.begin") }
        let newCursor = SyncCursor(epoch: sync.begin.epoch, seq: sync.begin.head)
        var update = ReplicaUpdate(
            cause: sync.begin.mode == .snapshot ? .snapshot : .resume, changes: [], events: [],
            eventsLost: message.eventsLost, cursor: newCursor)
        if sync.begin.mode == .snapshot {
            var fresh: [EntityKey: Entity] = [:]
            var ignored: [EntityChange] = []
            try Replica.apply(sync.ops, to: &fresh, changes: &ignored, events: &update.events, maxEntities: maxEntities)
            // Report the difference between the old store and the new one.
            for entity in fresh.values.sorted(by: { $0.rev < $1.rev }) where store[entity.key] != entity {
                update.changes.append(.put(entity))
            }
            for key in store.keys.sorted() where fresh[key] == nil {
                update.changes.append(.removed(key))
            }
            store = fresh
        } else {
            var next = store
            try Replica.apply(sync.ops, to: &next, changes: &update.changes, events: &update.events, maxEntities: maxEntities)
            store = next
        }
        pending = nil
        cursor = newCursor
        return update
    }

    /// Handles one live `delta` frame as one transaction. Each op must continue the cursor with no gap.
    public mutating func delta(_ ops: [Op]) throws(SyncError) -> ReplicaUpdate {
        guard pending == nil else { throw .unexpected("delta during a sync") }
        guard let current = cursor else { throw .unexpected("delta before the first sync") }
        var expected = current.seq
        for op in ops {
            guard expected < UInt64.max, op.seq == expected + 1 else { throw .gap(expected: expected &+ 1, got: op.seq) }
            expected = op.seq
        }
        let newCursor = SyncCursor(epoch: current.epoch, seq: expected)
        var update = ReplicaUpdate(cause: .live, changes: [], events: [], eventsLost: false, cursor: newCursor)
        var next = store
        try Replica.apply(ops, to: &next, changes: &update.changes, events: &update.events, maxEntities: maxEntities)
        store = next
        cursor = newCursor
        return update
    }

    /// Checks the `head` of a `pong`. It must equal the cursor, because the control queue of the daemon is in order.
    public func check(pongHead head: UInt64) throws(SyncError) {
        guard pending == nil, let cursor else { return }
        guard head == cursor.seq else { throw .gap(expected: cursor.seq, got: head) }
    }

    private static func apply(
        _ ops: [Op], to store: inout [EntityKey: Entity], changes: inout [EntityChange], events: inout [ReplicaEvent],
        maxEntities: Int
    ) throws(SyncError) {
        var changeIndex: [EntityKey: Int] = [:]
        func record(_ change: EntityChange, _ changes: inout [EntityChange], _ index: inout [EntityKey: Int]) {
            if let position = index[change.key] {
                changes[position] = change
            } else {
                index[change.key] = changes.count
                changes.append(change)
            }
        }
        for op in ops {
            switch op {
            case .put(let seq, let key, let data):
                let entity = Entity(key: key, rev: seq, data: data)
                store[key] = entity
                guard store.count <= maxEntities else { throw .limit("too many entities") }
                record(.put(entity), &changes, &changeIndex)
            case .del(_, let key):
                if store.removeValue(forKey: key) != nil { record(.removed(key), &changes, &changeIndex) }
            case .event(let seq, let name, let data, let tsMs):
                events.append(ReplicaEvent(seq: seq, name: name, data: data, tsMs: tsMs))
            case .unrecognized:
                // A later protocol can add an op kind. The cursor moves, the state does not change.
                break
            }
        }
    }
}

/// One change that a daemon wants to publish.
public enum Change: Sendable, Equatable {
    /// Set the whole value of an entity. `data` holds the fields.
    case put(EntityKey, data: [String: JSONValue])
    /// Remove an entity.
    case delete(EntityKey)
    /// A hint for a notification. It does not change the state.
    case event(name: String, data: JSONValue, tsMs: Int64)

    /// A `put` of a typed record.
    public static func put<Record: EntityRecord>(id: String, _ record: Record) -> Change {
        .put(EntityKey(kind: Record.kind, id: id), data: record.data.objectValue ?? [:])
    }

    /// A `delete` by kind and `id`.
    public static func delete(kind: String, id: String) -> Change {
        .delete(EntityKey(kind: kind, id: id))
    }
}

/// The result of `EntityStore.apply`.
public struct AppliedBatch: Sendable, Equatable {
    /// The ops that the store made, in `seq` order. They go to each client as one transaction.
    public var ops: [Op]
    /// The keys of the `put` changes that the store refused, because one op would not fit into a control frame.
    public var oversized: [EntityKey]

    /// `true` when the batch changed nothing.
    public var isEmpty: Bool { ops.isEmpty }
}

/// What the daemon sends for one sync: the mode and the ops of one consistent cut.
public struct SyncPlan: Sendable, Equatable {
    /// Snapshot or delta.
    public var mode: SyncMode
    /// The epoch of the store.
    public var epoch: String
    /// Delta mode only: the cursor `seq` of the client.
    public var from: UInt64?
    /// The `head` of the cut.
    public var head: UInt64
    /// The ops, in ascending `seq` order. Gaps are normal, because old values are gone.
    public var ops: [Op]
    /// `true` when the client missed events that the store does not hold.
    public var eventsLost: Bool

    /// The control messages of the sync: `sync.begin`, zero or more `sync.items`, `sync.end`.
    ///
    /// One `sync.items` payload stays below `maxItemsPayload` bytes when its ops allow it.
    /// An op that is larger goes alone into one message.
    public func messages(maxItemsPayload: Int) -> [ControlMessage] {
        var messages: [ControlMessage] = [.syncBegin(SyncBegin(mode: mode, epoch: epoch, from: from, head: head))]
        // The bytes of `{"ops":[],"t":"sync.items"}`.
        let overhead = 27
        var chunk: [Op] = []
        var chunkBytes = overhead
        for op in ops {
            let size = op.json.encodedByteCount + 1
            if !chunk.isEmpty, chunkBytes + size > maxItemsPayload {
                messages.append(.syncItems(chunk))
                chunk = []
                chunkBytes = overhead
            }
            chunk.append(op)
            chunkBytes += size
        }
        if !chunk.isEmpty { messages.append(.syncItems(chunk)) }
        messages.append(.syncEnd(SyncEnd(head: head, eventsLost: eventsLost)))
        return messages
    }
}

/// The state store of one daemon run: the newest value of each entity, with sequence numbers.
///
/// It is a value type with no I/O. A copy is one consistent cut.
/// It keeps no log of old values. It keeps the newest value of each entity with its `rev`,
/// the tombstones of the newest removed entities, and the newest `event` ops.
/// So its memory has a bound for a bounded count of entities, and a client can resume from a cursor.
public struct EntityStore: Sendable {
    /// The UUID of this daemon run. Each sequence number belongs to it.
    public let epoch: String
    /// The `seq` of the newest op, or 0 when no op exists.
    public private(set) var head: UInt64 = 0
    /// The `seq` of the newest tombstone that the store dropped, or 0. A cursor below it gets a snapshot.
    public private(set) var floor: UInt64 = 0

    private var entities: [EntityKey: Entity] = [:]
    private var tombstoneSeq: [EntityKey: UInt64] = [:]
    /// The tombstones in `seq` order. An entry is stale when `tombstoneSeq` has another value for its key.
    private var tombstoneQueue: [(seq: UInt64, key: EntityKey)] = []
    private var tombstoneQueueStart = 0
    private var events: [Op] = []
    private var eventsStart = 0
    /// The `seq` of the newest event that left the ring, or 0.
    private var droppedEventSeq: UInt64 = 0

    private let maxTombstones: Int
    private let maxEvents: Int
    private let maxOpBytes: Int

    /// Creates an empty store.
    /// - Parameters:
    ///   - epoch: a new UUID for each daemon start.
    ///   - limits: the tombstone count, the event count and the control frame limit come from here.
    public init(epoch: String, limits: Limits = .standard) {
        self.epoch = epoch
        self.maxTombstones = max(0, limits.tombstones)
        self.maxEvents = max(0, limits.eventRing)
        // One op must fit into a `delta` frame. 64 bytes cover the rest of the message.
        self.maxOpBytes = max(0, limits.maxControl - 64)
    }

    /// The count of entities.
    public var count: Int { entities.count }

    /// The entity with this key, or `nil`.
    public func entity(_ key: EntityKey) -> Entity? {
        entities[key]
    }

    /// The `rev` of the entity with this key, or `nil` when it does not exist.
    public func rev(of key: EntityKey) -> UInt64? {
        entities[key]?.rev
    }

    /// Each entity, in the order of the keys.
    public var allEntities: [Entity] {
        entities.values.sorted { $0.key < $1.key }
    }

    /// Each entity of one kind, in the order of the `id` values.
    public func entities(ofKind kind: String) -> [Entity] {
        entities.values.filter { $0.key.kind == kind }.sorted { $0.key < $1.key }
    }

    /// Applies a batch of changes and gives each resulting op the next `seq`.
    ///
    /// The ops of one call are one transaction for each client.
    /// A `put` with the same data as the current value makes no op, so a caller can publish again with no cost.
    /// A `delete` of an absent entity makes no op.
    /// A `put` whose op is larger than a control frame makes no op; its key is in `oversized`.
    public mutating func apply(_ changes: [Change]) -> AppliedBatch {
        var batch = AppliedBatch(ops: [], oversized: [])
        for change in changes {
            switch change {
            case .put(let key, let members):
                let data = JSONValue.object(members)
                if entities[key]?.data == data { continue }
                let op = Op.put(seq: head + 1, key: key, data: data)
                guard op.json.encodedByteCount <= maxOpBytes else {
                    batch.oversized.append(key)
                    continue
                }
                head += 1
                entities[key] = Entity(key: key, rev: head, data: data)
                // The entity exists again, so its tombstone has no use.
                tombstoneSeq[key] = nil
                batch.ops.append(op)
            case .delete(let key):
                guard entities.removeValue(forKey: key) != nil else { continue }
                head += 1
                addTombstone(key: key, seq: head)
                batch.ops.append(.del(seq: head, key: key))
            case .event(let name, let data, let tsMs):
                let op = Op.event(seq: head + 1, name: name, data: data, tsMs: tsMs)
                guard op.json.encodedByteCount <= maxOpBytes else { continue }
                head += 1
                addEvent(op)
                batch.ops.append(op)
            }
        }
        return batch
    }

    private mutating func addTombstone(key: EntityKey, seq: UInt64) {
        tombstoneSeq[key] = seq
        tombstoneQueue.append((seq, key))
        while tombstoneSeq.count > maxTombstones, tombstoneQueueStart < tombstoneQueue.count {
            let oldest = tombstoneQueue[tombstoneQueueStart]
            tombstoneQueueStart += 1
            if tombstoneSeq[oldest.key] == oldest.seq {
                tombstoneSeq[oldest.key] = nil
                floor = oldest.seq
            }
        }
        // Drop the consumed and the stale entries when they are the larger part of the queue.
        if tombstoneQueue.count > 2 * tombstoneSeq.count + 64 {
            tombstoneQueue = tombstoneQueue[tombstoneQueueStart...].filter { tombstoneSeq[$0.key] == $0.seq }
            tombstoneQueueStart = 0
        }
    }

    private mutating func addEvent(_ op: Op) {
        events.append(op)
        while events.count - eventsStart > maxEvents {
            droppedEventSeq = events[eventsStart].seq
            eventsStart += 1
        }
        if eventsStart > maxEvents + 64 {
            events.removeFirst(eventsStart)
            eventsStart = 0
        }
    }

    /// Decides the sync for a client and takes one consistent cut at `head`.
    ///
    /// The mode is `snapshot` when the cursor is absent, names another epoch, is above `head`, is below `floor`,
    /// or when the feature `sync.delta` is not common. In each other case the mode is `delta`.
    public func plan(resume: SyncCursor?, deltaSupported: Bool) -> SyncPlan {
        guard let resume, deltaSupported, resume.epoch == epoch, resume.seq <= head, resume.seq >= floor else {
            let puts = entities.values.sorted { $0.rev < $1.rev }.map { Op.put(seq: $0.rev, key: $0.key, data: $0.data) }
            // A snapshot carries no events, so the client cannot know which ones it missed.
            return SyncPlan(mode: .snapshot, epoch: epoch, from: nil, head: head, ops: puts, eventsLost: true)
        }
        let from = resume.seq
        var ops: [Op] = []
        for entity in entities.values where entity.rev > from {
            ops.append(.put(seq: entity.rev, key: entity.key, data: entity.data))
        }
        for (key, seq) in tombstoneSeq where seq > from {
            ops.append(.del(seq: seq, key: key))
        }
        for op in events[eventsStart...] where op.seq > from {
            ops.append(op)
        }
        ops.sort { $0.seq < $1.seq }
        return SyncPlan(mode: .delta, epoch: epoch, from: from, head: head, ops: ops, eventsLost: from < droppedEventSeq)
    }

    /// `true` when the precondition holds: the entity exists and has this `rev`.
    public func holds(_ precondition: Precondition) -> Bool {
        entities[precondition.key]?.rev == precondition.rev
    }

    /// The count of tombstones that the store holds. For tests and for diagnosis.
    public var tombstoneCount: Int { tombstoneSeq.count }

    /// The count of events that the store holds. For tests and for diagnosis.
    public var eventCount: Int { events.count - eventsStart }
}

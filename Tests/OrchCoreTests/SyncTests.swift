import OrchCore
import Testing

/// Runs one sync from a store into a replica through the real messages. Returns the plan and the update.
@discardableResult
func runSync(
    _ store: EntityStore, into replica: inout Replica, deltaSupported: Bool = true, maxItemsPayload: Int = 65_536
) throws -> (plan: SyncPlan, update: ReplicaUpdate) {
    let plan = store.plan(resume: replica.cursor, deltaSupported: deltaSupported)
    var update: ReplicaUpdate?
    for message in plan.messages(maxItemsPayload: maxItemsPayload) {
        // Each message goes through its bytes, as on a link.
        switch try ControlMessage.decode(payload: message.payload()) {
        case .syncBegin(let begin): try replica.begin(begin)
        case .syncItems(let ops): try replica.items(ops)
        case .syncEnd(let end): update = try replica.end(end)
        default: Issue.record("unexpected message \(message.type)")
        }
    }
    return (plan, try #require(update))
}

/// `true` when the replica holds the same entities with the same `rev` values as the store, and the same cursor.
func converged(_ store: EntityStore, _ replica: Replica) -> Bool {
    replica.cursor == SyncCursor(epoch: store.epoch, seq: store.head) && replica.allEntities == store.allEntities
}

func agentKey(_ id: String) -> EntityKey { EntityKey(kind: "agent", id: id) }

@Suite("State sync")
struct SyncTests {
    @Test("the store gives each op the next seq, and rev is the seq of the last put")
    func sequenceNumbers() {
        var store = EntityStore(epoch: "e1")
        #expect(store.head == 0)
        let batch = store.apply([
            .put(agentKey("a"), data: ["n": 1]), .put(agentKey("b"), data: ["n": 2]),
            .event(name: "agent.turn_done", data: ["agent": "a"], tsMs: 5), .delete(agentKey("a")),
        ])
        #expect(batch.ops.map(\.seq) == [1, 2, 3, 4])
        #expect(store.head == 4)
        #expect(store.rev(of: agentKey("b")) == 2)
        #expect(store.entity(agentKey("a")) == nil)
        #expect(store.count == 1)
        #expect(store.holds(Precondition(key: agentKey("b"), rev: 2)))
        #expect(!store.holds(Precondition(key: agentKey("b"), rev: 1)))
        #expect(!store.holds(Precondition(key: agentKey("a"), rev: 1)))
    }

    @Test("a put with equal data and a delete of an absent entity make no op")
    func noOpChanges() {
        var store = EntityStore(epoch: "e1")
        #expect(store.apply([.put(agentKey("a"), data: ["n": 1])]).ops.count == 1)
        #expect(store.apply([.put(agentKey("a"), data: ["n": 1])]).isEmpty)
        #expect(store.apply([.delete(agentKey("zz"))]).isEmpty)
        #expect(store.head == 1)
    }

    @Test("a put that does not fit into a control frame is refused")
    func oversizedPut() {
        var limits = Limits()
        limits.maxControl = 1_024
        var store = EntityStore(epoch: "e1", limits: limits)
        let batch = store.apply([
            .put(agentKey("big"), data: ["text": .string(String(repeating: "x", count: 2_000))]),
            .put(agentKey("small"), data: ["n": 1]),
        ])
        #expect(batch.oversized == [agentKey("big")])
        #expect(batch.ops.map(\.seq) == [1])
        #expect(store.entity(agentKey("big")) == nil)
    }

    @Test("a snapshot, then live deltas: the replica equals the store")
    func snapshotThenDeltas() throws {
        var store = EntityStore(epoch: "e1")
        _ = store.apply([.put(agentKey("a"), data: ["n": 1]), .put(agentKey("b"), data: ["n": 2]), .delete(agentKey("a"))])
        var replica = Replica()
        let first = try runSync(store, into: &replica)
        #expect(first.plan.mode == .snapshot)
        #expect(first.plan.eventsLost)
        #expect(first.update.cause == .snapshot)
        #expect(first.update.changes == [.put(Entity(key: agentKey("b"), rev: 2, data: ["n": 2]))])
        #expect(converged(store, replica))

        let batch = store.apply([.put(agentKey("c"), data: ["n": 3]), .put(agentKey("b"), data: ["n": 9]), .delete(agentKey("c"))])
        let update = try replica.delta(batch.ops)
        #expect(update.cause == .live)
        #expect(update.cursor == SyncCursor(epoch: "e1", seq: 6))
        // One change for each key, in the order of the first op of the key.
        #expect(update.changes == [.removed(agentKey("c")), .put(Entity(key: agentKey("b"), rev: 5, data: ["n": 9]))])
        #expect(converged(store, replica))
        #expect(throws: Never.self) { try replica.check(pongHead: 6) }
    }

    @Test("a resume inside the log gives a delta sync with the newest values only")
    func resumeInsideLog() throws {
        var store = EntityStore(epoch: "e1")
        _ = store.apply([.put(agentKey("a"), data: ["n": 1]), .put(agentKey("b"), data: ["n": 2])])
        var replica = Replica()
        try runSync(store, into: &replica)
        // The client is away. The store changes.
        _ = store.apply([.put(agentKey("a"), data: ["n": 10])])
        _ = store.apply([.put(agentKey("a"), data: ["n": 11]), .delete(agentKey("b"))])
        _ = store.apply([.event(name: "agent.turn_done", data: ["agent": "a"], tsMs: 7), .put(agentKey("c"), data: [:])])
        let result = try runSync(store, into: &replica)
        #expect(result.plan.mode == .delta)
        #expect(result.plan.from == 2)
        #expect(result.plan.head == 7)
        // seq 3 is gone: only the newest value of "a" goes out.
        #expect(result.plan.ops.map(\.seq) == [4, 5, 6, 7])
        #expect(!result.plan.eventsLost)
        #expect(result.update.cause == .resume)
        #expect(result.update.events.map(\.name) == ["agent.turn_done"])
        #expect(converged(store, replica))

        // A resume with no change gives an empty delta sync.
        let empty = try runSync(store, into: &replica)
        #expect(empty.plan.mode == .delta)
        #expect(empty.plan.ops.isEmpty)
        #expect(empty.plan.messages(maxItemsPayload: 65_536).count == 2)
        #expect(empty.update.changes.isEmpty)
    }

    @Test("a resume from a compacted cursor gives a snapshot")
    func resumeFromCompactedCursor() throws {
        var limits = Limits()
        limits.tombstones = 2
        var store = EntityStore(epoch: "e1", limits: limits)
        _ = store.apply((0..<5).map { .put(agentKey("a\($0)"), data: [:]) })
        var replica = Replica()
        try runSync(store, into: &replica)
        #expect(replica.cursor?.seq == 5)
        // Three deletes with room for two tombstones: the oldest tombstone (seq 6) leaves, so floor is 6.
        _ = store.apply([.delete(agentKey("a0")), .delete(agentKey("a1")), .delete(agentKey("a2"))])
        #expect(store.floor == 6)
        #expect(store.tombstoneCount == 2)
        let result = try runSync(store, into: &replica)
        #expect(result.plan.mode == .snapshot)
        #expect(result.update.cause == .snapshot)
        // The snapshot removes the entities that the replica still had.
        #expect(result.update.changes == [.removed(agentKey("a0")), .removed(agentKey("a1")), .removed(agentKey("a2"))])
        #expect(converged(store, replica))

        // A cursor at the floor is still inside the log.
        let atFloor = store.plan(resume: SyncCursor(epoch: "e1", seq: 6), deltaSupported: true)
        #expect(atFloor.mode == .delta)
        #expect(atFloor.ops.map(\.seq) == [7, 8])
    }

    @Test("a new epoch gives a snapshot")
    func newEpoch() throws {
        var old = EntityStore(epoch: "e1")
        _ = old.apply([.put(agentKey("a"), data: ["n": 1]), .put(agentKey("gone"), data: [:])])
        var replica = Replica()
        try runSync(old, into: &replica)
        // The daemon restarts. Its new store has a new epoch and starts at seq 1.
        var fresh = EntityStore(epoch: "e2")
        _ = fresh.apply([.put(agentKey("a"), data: ["n": 1])])
        let result = try runSync(fresh, into: &replica)
        #expect(result.plan.mode == .snapshot)
        #expect(replica.cursor == SyncCursor(epoch: "e2", seq: 1))
        #expect(result.update.changes == [.removed(agentKey("gone"))])
        #expect(converged(fresh, replica))
    }

    @Test("a cursor above head, or no common sync.delta feature, gives a snapshot")
    func otherSnapshotCases() {
        var store = EntityStore(epoch: "e1")
        _ = store.apply([.put(agentKey("a"), data: [:])])
        #expect(store.plan(resume: SyncCursor(epoch: "e1", seq: 2), deltaSupported: true).mode == .snapshot)
        #expect(store.plan(resume: SyncCursor(epoch: "e1", seq: 1), deltaSupported: false).mode == .snapshot)
        #expect(store.plan(resume: nil, deltaSupported: true).mode == .snapshot)
        #expect(store.plan(resume: SyncCursor(epoch: "e1", seq: 1), deltaSupported: true).mode == .delta)
        #expect(store.plan(resume: SyncCursor(epoch: "e1", seq: 0), deltaSupported: true).mode == .delta)
    }

    @Test("events_lost is true when the cursor is older than the oldest event in the ring")
    func eventsLost() {
        var limits = Limits()
        limits.eventRing = 2
        var store = EntityStore(epoch: "e1", limits: limits)
        _ = store.apply((0..<5).map { .event(name: "e\($0)", data: [:], tsMs: 0) })
        #expect(store.eventCount == 2)
        // The events 1 to 3 left the ring. A cursor at 2 missed event 3.
        #expect(store.plan(resume: SyncCursor(epoch: "e1", seq: 2), deltaSupported: true).eventsLost)
        let atThree = store.plan(resume: SyncCursor(epoch: "e1", seq: 3), deltaSupported: true)
        #expect(!atThree.eventsLost)
        #expect(atThree.ops.map(\.seq) == [4, 5])
    }

    @Test("a put after a delete removes the tombstone")
    func tombstoneLeavesOnPut() throws {
        var store = EntityStore(epoch: "e1")
        _ = store.apply([.put(agentKey("a"), data: ["n": 1])])
        var replica = Replica()
        try runSync(store, into: &replica)
        _ = store.apply([.delete(agentKey("a")), .put(agentKey("a"), data: ["n": 2])])
        #expect(store.tombstoneCount == 0)
        let result = try runSync(store, into: &replica)
        #expect(result.plan.ops.map(\.seq) == [3])
        #expect(converged(store, replica))
    }

    @Test("many deletes keep the tombstone memory bounded")
    func tombstoneBound() {
        var limits = Limits()
        limits.tombstones = 8
        var store = EntityStore(epoch: "e1", limits: limits)
        for round in 0..<1_000 {
            _ = store.apply([.put(agentKey("a\(round % 20)"), data: ["r": .int(Int64(round))])])
            _ = store.apply([.delete(agentKey("a\(round % 20)"))])
        }
        #expect(store.tombstoneCount == 8)
        #expect(store.floor > 0)
        #expect(store.floor < store.head)
    }

    @Test("sync.items payloads stay below the limit, and one large op goes alone")
    func itemsChunks() throws {
        var store = EntityStore(epoch: "e1")
        _ = store.apply((0..<50).map { .put(agentKey("a\($0)"), data: ["text": .string(String(repeating: "x", count: 100))]) })
        _ = store.apply([.put(agentKey("big"), data: ["text": .string(String(repeating: "y", count: 3_000))])])
        let messages = store.plan(resume: nil, deltaSupported: true).messages(maxItemsPayload: 1_024)
        #expect(messages.count > 5)
        var large = 0
        for message in messages {
            guard case .syncItems(let ops) = message else { continue }
            let size = message.payload().count
            if size > 1_024 {
                large += 1
                #expect(ops.count == 1)
            }
        }
        #expect(large == 1)
        var replica = Replica()
        try runSync(store, into: &replica, maxItemsPayload: 1_024)
        #expect(converged(store, replica))
    }

    @Test("the replica detects each break of the sequence rules")
    func gapDetection() throws {
        var store = EntityStore(epoch: "e1")
        _ = store.apply([.put(agentKey("a"), data: [:]), .put(agentKey("b"), data: [:])])
        var replica = Replica()
        try runSync(store, into: &replica)

        // A live op must continue the cursor.
        var copy = replica
        #expect(throws: SyncError.gap(expected: 3, got: 4)) { try copy.delta([.del(seq: 4, key: agentKey("a"))]) }
        #expect(throws: SyncError.gap(expected: 3, got: 2)) { try copy.delta([.del(seq: 2, key: agentKey("a"))]) }
        #expect(throws: SyncError.gap(expected: 4, got: 5)) {
            try copy.delta([.del(seq: 3, key: agentKey("a")), .del(seq: 5, key: agentKey("b"))])
        }
        // A failed transaction changes nothing.
        #expect(copy.allEntities == replica.allEntities)
        #expect(copy.cursor == replica.cursor)
        // A pong must show the cursor seq.
        #expect(throws: SyncError.gap(expected: 2, got: 3)) { try replica.check(pongHead: 3) }

        // Sync ops must ascend and stay at or below head.
        copy = replica
        try copy.begin(SyncBegin(mode: .delta, epoch: "e1", from: 2, head: 5))
        try copy.items([.del(seq: 4, key: agentKey("a"))])
        #expect(throws: SyncError.order(previous: 4, got: 4, head: 5)) { try copy.items([.del(seq: 4, key: agentKey("b"))]) }
        copy = replica
        try copy.begin(SyncBegin(mode: .delta, epoch: "e1", from: 2, head: 5))
        #expect(throws: SyncError.order(previous: 2, got: 6, head: 5)) { try copy.items([.del(seq: 6, key: agentKey("b"))]) }
        copy = replica
        try copy.begin(SyncBegin(mode: .delta, epoch: "e1", from: 2, head: 5))
        #expect(throws: SyncError.order(previous: 2, got: 2, head: 5)) { try copy.items([.del(seq: 2, key: agentKey("b"))]) }

        // sync.begin must match the cursor in delta mode.
        copy = replica
        #expect(throws: SyncError.self) { try copy.begin(SyncBegin(mode: .delta, epoch: "e9", from: 2, head: 5)) }
        #expect(throws: SyncError.self) { try copy.begin(SyncBegin(mode: .delta, epoch: "e1", from: 1, head: 5)) }
        #expect(throws: SyncError.self) { try copy.begin(SyncBegin(mode: .delta, epoch: "e1", from: 2, head: 1)) }
        #expect(throws: SyncError.self) { try copy.begin(SyncBegin(mode: .unrecognized("patch"), epoch: "e1", head: 5)) }
        var empty = Replica()
        #expect(throws: SyncError.self) { try empty.begin(SyncBegin(mode: .delta, epoch: "e1", from: 0, head: 5)) }
        #expect(throws: SyncError.self) { try empty.delta([]) }

        // The phases must be in order.
        copy = replica
        #expect(throws: SyncError.self) { try copy.items([]) }
        #expect(throws: SyncError.self) { _ = try copy.end(SyncEnd(head: 2, eventsLost: false)) }
        try copy.begin(SyncBegin(mode: .snapshot, epoch: "e1", head: 2))
        #expect(copy.isSyncing)
        #expect(throws: SyncError.self) { try copy.begin(SyncBegin(mode: .snapshot, epoch: "e1", head: 2)) }
        #expect(throws: SyncError.self) { try copy.delta([]) }
        #expect(throws: SyncError.self) { _ = try copy.end(SyncEnd(head: 3, eventsLost: false)) }
    }

    @Test("a sync that did not end changes nothing")
    func abortedSync() throws {
        var store = EntityStore(epoch: "e1")
        _ = store.apply([.put(agentKey("a"), data: ["n": 1])])
        var replica = Replica()
        try runSync(store, into: &replica)
        let before = replica.allEntities
        try replica.begin(SyncBegin(mode: .snapshot, epoch: "e2", head: 9))
        try replica.items([.put(seq: 3, key: agentKey("z"), data: [:])])
        replica.abortSync()
        #expect(replica.allEntities == before)
        #expect(replica.cursor == SyncCursor(epoch: "e1", seq: 1))
        replica.dropCursor()
        #expect(replica.cursor == nil)
        #expect(replica.allEntities == before)
    }

    @Test("an op of an unknown kind moves the cursor and changes nothing")
    func unrecognizedOp() throws {
        var store = EntityStore(epoch: "e1")
        _ = store.apply([.put(agentKey("a"), data: [:])])
        var replica = Replica()
        try runSync(store, into: &replica)
        let update = try replica.delta([.unrecognized(seq: 2, body: ["op": "patch", "seq": 2])])
        #expect(update.changes.isEmpty)
        #expect(replica.cursor?.seq == 2)
    }

    @Test("the replica refuses more entities than its limit")
    func replicaLimit() throws {
        var replica = Replica(maxEntities: 3)
        try replica.begin(SyncBegin(mode: .snapshot, epoch: "e1", head: 10))
        try replica.items((1...4).map { .put(seq: UInt64($0), key: agentKey("a\($0)"), data: [:]) })
        #expect(throws: SyncError.self) { _ = try replica.end(SyncEnd(head: 10, eventsLost: true)) }
        var second = Replica(maxEntities: 3)
        try second.begin(SyncBegin(mode: .snapshot, epoch: "e1", head: 100))
        #expect(throws: SyncError.self) { try second.items((1...7).map { .del(seq: UInt64($0), key: agentKey("a")) }) }
    }

    @Test("typed access gives the records of one kind")
    func typedAccess() throws {
        var store = EntityStore(epoch: "e1")
        _ = store.apply([
            .put(id: "cc:1", AgentRecord(title: "auth-fixes", state: .working)),
            .put(id: "cc:2", AgentRecord(title: "api-tests", state: .ready)),
            .put(EntityKey(kind: "agent", id: "cc:bad"), data: ["title": 5]),
            .put(id: "m-1", MachineRecord(host: "worker")),
        ])
        var replica = Replica()
        try runSync(store, into: &replica)
        let agents = replica.records(AgentRecord.self)
        #expect(agents.map(\.id) == ["cc:1", "cc:2"])
        #expect(agents.map(\.record.title) == ["auth-fixes", "api-tests"])
        #expect(agents.map(\.rev) == [1, 2])
        #expect(replica.record(MachineRecord.self, id: "m-1")?.host == "worker")
        #expect(replica.record(AgentRecord.self, id: "cc:bad") == nil)
        #expect(replica.entities(ofKind: "agent").count == 3)
        #expect(replica.entity(kind: "machine", id: "m-1")?.rev == 4)
        #expect(store.entities(ofKind: "agent").count == 3)
    }

    @Test("random ops with random disconnects: the replica equals the store")
    func randomConvergence() async {
        await forEachSeed(propertySeeds(300)) { seed in try self.randomConvergence(seed: seed) }
    }

    /// One seed of `randomConvergence`.
    private func randomConvergence(seed: Int) throws {
        var random = SeededRandom(seed: UInt64(seed))
        var limits = Limits()
        limits.tombstones = random.next(in: 1...6)
        limits.eventRing = random.next(in: 1...6)
        var store = EntityStore(epoch: "e1", limits: limits)
        var replica = Replica()
        var connected = false
        for _ in 0..<random.next(in: 20...120) {
            let roll = random.next(in: 0...99)
            if roll < 8 {
                connected = false
            } else if roll < 12 {
                // A daemon restart: a new epoch and an empty store.
                store = EntityStore(epoch: "e\(random.next())", limits: limits)
                connected = false
            } else if !connected, roll < 40 {
                try runSync(store, into: &replica, maxItemsPayload: random.next(in: 40...400))
                connected = true
                #expect(converged(store, replica), "seed \(seed)")
            } else {
                var changes: [Change] = []
                for _ in 0..<random.next(in: 1...4) {
                    let key = agentKey("a\(random.next(in: 0...7))")
                    switch random.next(in: 0...9) {
                    case 0...5: changes.append(.put(key, data: ["v": .int(Int64(random.next(in: 0...3)))]))
                    case 6...8: changes.append(.delete(key))
                    default: changes.append(.event(name: "tick", data: [:], tsMs: 0))
                    }
                }
                let batch = store.apply(changes)
                if connected, !batch.isEmpty {
                    _ = try replica.delta(batch.ops)
                    #expect(converged(store, replica), "seed \(seed)")
                }
            }
        }
        try runSync(store, into: &replica)
        #expect(converged(store, replica), "seed \(seed)")
    }
}

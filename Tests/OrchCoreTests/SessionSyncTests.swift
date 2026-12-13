import OrchCore
import Testing

/// State sync through both sessions, the hub and simulated wires.
@Suite("Sync through the sessions")
struct SessionSyncTests {
    private func agent(_ name: String, _ status: String = "working") -> Change {
        .put(agentKey(name), data: ["name": .string(name), "status": .string(status)])
    }

    @Test("a new client gets a snapshot, then each batch as one delta")
    func snapshotThenDeltas() {
        let world = SimWorld()
        world.publish([agent("auth-fixes"), agent("api-tests")])
        world.publish([agent("docs")])
        world.start()
        world.settle()
        #expect(world.isCurrent())
        #expect(world.clients[0].updates.map(\.cause) == [.snapshot])
        #expect(world.clients[0].updates.first?.changes.count == 3)
        #expect(world.clients[0].updates.first?.eventsLost == true)

        world.publish([agent("auth-fixes", "blocked"), .delete(agentKey("docs"))])
        world.publish([.event(name: "agent.finished", data: ["agent": "api-tests"], tsMs: 1_765_400_000_000)])
        world.settle()
        #expect(world.isCurrent())
        #expect(world.clients[0].updates.map(\.cause) == [.snapshot, .live, .live])
        #expect(world.clients[0].updates[1].changes.count == 2)
        #expect(world.clients[0].updates[1].cursor.seq == 5)
        #expect(world.clients[0].updates[2].events.map(\.name) == ["agent.finished"])
        #expect(world.clients[0].session.replica.count == 2)
        // A batch that changes nothing sends nothing.
        world.publish([agent("auth-fixes", "blocked")])
        world.settle()
        #expect(world.clients[0].updates.count == 3)
    }

    @Test("a client that returns inside the log gets only the changes after its cursor")
    func resumeInsideLog() {
        let world = SimWorld()
        world.publish((0..<20).map { agent("agent-\($0)") })
        world.start()
        world.settle()
        world.cutLink()
        world.settle()
        #expect(world.clients[0].state == .backoff)
        world.publish([agent("agent-3", "blocked"), .delete(agentKey("agent-4"))])
        world.publish([.event(name: "agent.finished", data: ["agent": "agent-3"], tsMs: 1_765_400_000_000)])
        // The replica keeps its content while the link is down.
        #expect(world.clients[0].session.replica.count == 20)
        world.run(until: { world.clients[0].state == .live })
        #expect(world.isCurrent())
        let update = world.clients[0].updates.last
        #expect(update?.cause == .resume)
        #expect(update?.changes.count == 2)
        #expect(update?.events.count == 1)
        #expect(update?.eventsLost == false)
    }

    @Test("a client that returns with a compacted cursor gets a snapshot")
    func resumeFromCompactedCursor() {
        var limits = Limits.standard
        limits.tombstones = 4
        let world = SimWorld(limits: limits)
        world.publish((0..<20).map { agent("agent-\($0)") })
        world.start()
        world.settle()
        world.cutLink()
        world.settle()
        // More deletes than the store keeps tombstones for.
        for index in 0..<6 { world.publish([.delete(agentKey("agent-\(index)"))]) }
        #expect(world.hub.store.floor > world.clients[0].session.replica.cursor?.seq ?? .max)
        world.run(until: { world.clients[0].state == .live })
        #expect(world.isCurrent())
        #expect(world.clients[0].updates.last?.cause == .snapshot)
        // The snapshot reports the difference to the old replica.
        #expect(world.clients[0].updates.last?.changes.count == 6)
        #expect(world.clients[0].session.replica.count == 14)
    }

    @Test("a new epoch of the daemon gives a snapshot")
    func newEpoch() {
        let world = SimWorld()
        world.publish([agent("auth-fixes"), agent("api-tests")])
        world.start()
        world.run(for: 20_000)
        world.restartServer()
        world.publish([agent("docs")])
        world.run(until: { world.clients[0].state == .live })
        #expect(world.isCurrent())
        #expect(world.clients[0].session.replica.cursor?.epoch == "epoch-2")
        #expect(world.clients[0].updates.last?.cause == .snapshot)
        #expect(world.clients[0].session.replica.allEntities.map(\.key) == [agentKey("docs")])
        #expect(world.clients[0].session.status.daemon?.epoch == "epoch-2")
    }

    @Test("a client with no sync.delta feature gets a snapshot on each link")
    func noDeltaFeature() {
        let world = SimWorld(clients: 0)
        let index = world.addClient(instance: "old-app", features: [OrchProtocol.Feature.streamTerm])
        world.publish([agent("auth-fixes")])
        world.start(index)
        world.settle()
        world.cutLink(index)
        world.run(until: { world.clients[index].state == .live })
        #expect(world.clients[index].updates.map(\.cause) == [.snapshot, .snapshot])
        #expect(world.clients[index].session.status.features == [OrchProtocol.Feature.streamTerm])
        #expect(world.isCurrent(index))
    }

    @Test("a state that is larger than one control frame arrives in several sync.items frames")
    func largeSnapshot() {
        let world = SimWorld()
        let text = String(repeating: "x", count: 30_000)
        world.publish((0..<100).map { .put(agentKey("agent-\($0)"), data: ["log": .string(text)]) })
        world.start()
        world.settle()
        #expect(world.isCurrent())
        #expect(world.clients[0].updates.count == 1)
        #expect(world.clients[0].session.replica.count == 100)
    }

    @Test("a batch that is larger than one control frame stays one transaction on the client")
    func largeBatch() {
        let world = SimWorld(clients: 2)
        world.startAll()
        world.settle()
        let text = String(repeating: "y", count: 60_000)
        world.publish((0..<30).map { .put(agentKey("agent-\($0)"), data: ["log": .string(text)]) })
        world.publish([agent("after")])
        world.settle()
        for index in 0..<2 {
            #expect(world.isCurrent(index))
            // The check of each update against the store history proves that no part of the batch was visible alone.
            #expect(world.clients[index].updates.map(\.cause) == [.snapshot, .resume, .live])
            #expect(world.clients[index].updates[1].changes.count == 30)
            #expect(world.clients[index].state == .live)
        }
    }

    @Test("an entity that is larger than one control frame is not stored, and the daemon continues")
    func oversizedEntity() {
        let world = SimWorld()
        world.start()
        world.settle()
        let batch = world.publish([
            .put(agentKey("huge"), data: ["log": .string(String(repeating: "z", count: 1_100_000))]), agent("small"),
        ])
        world.settle()
        #expect(batch.oversized == [agentKey("huge")])
        #expect(world.hubLogs.contains { $0.contains("larger than one control frame") })
        #expect(world.isCurrent())
        #expect(world.clients[0].session.replica.count == 1)
    }

    @Test("four clients, one slow: the store and the other three never wait")
    func fourClientsOneSlow() {
        let world = SimWorld(clients: 4)
        world.startAll()
        world.settle()
        #expect(world.hub.clientCount == 4)
        // Client 3 stops reading its socket.
        world.clients[3].paused = true
        let text = String(repeating: "x", count: 60_000)
        var largestQueue = 0
        for round in 0..<120 {
            world.publish([.put(agentKey("agent-\(round % 7)"), data: ["log": .string(text), "round": .int(Int64(round))])])
            world.settle()
            for index in 0..<3 {
                #expect(world.isCurrent(index), "client \(index) is behind in round \(round)")
            }
            largestQueue = max(largestQueue, world.hub.clientCount == 4 ? world.hubQueue(3) : 0)
        }
        // The queue of the slow client has a bound, and the daemon closed that client.
        #expect(largestQueue <= world.limits.controlQueue)
        #expect(largestQueue > world.limits.controlQueue / 2)
        #expect(world.hub.clientCount == 3)
        #expect(world.hubLogs.contains { $0.contains("reads too slowly") })
        #expect((0..<3).allSatisfy { world.clients[$0].connects == 1 && world.clients[$0].state == .live })
        #expect(!world.isCurrent(3))

        // The slow client reads again: it sees the bye, dials, and resumes with its cursor.
        world.clients[3].paused = false
        world.run(until: { world.isCurrent(3) && world.clients[3].state == .live })
        #expect(world.isCurrent(3))
        #expect(world.clients[3].statuses.contains { $0.lastEnd == .bye(Bye(code: .slowConsumer)) })
        #expect(world.clients[3].connects == 2)
        #expect(world.clients[3].updates.last?.cause == .resume)
    }

    @Test("the frames of a sync do not count for the queue limit of a client")
    func largeStateDoesNotDropItsReader() {
        let world = SimWorld()
        let text = String(repeating: "x", count: 60_000)
        // 6 MB of state: more than the control queue limit of 4,194,304 bytes.
        world.publish((0..<100).map { .put(agentKey("agent-\($0)"), data: ["log": .string(text)]) })
        world.clients[0].paused = true
        world.start()
        world.settle()
        world.run(for: 1_000)
        world.clients[0].paused = false
        world.settle()
        #expect(world.isCurrent())
        #expect(world.clients[0].connects == 1)
        #expect(world.hubCloses.isEmpty)
    }

    /// Random changes of the store and random link faults for one seed. Returns the world after the faults stopped.
    private func faultScenario(seed: Int) -> (world: SimWorld, arrived: Bool) {
        var limits = Limits.standard
        limits.tombstones = 6
        limits.eventRing = 8
        let world = SimWorld(seed: UInt64(seed) &* 7_919 &+ 11, clients: 2, limits: limits)
        var random = SeededRandom(seed: UInt64(seed))
        world.plans = { random in
            (FaultPlan.random(seed: random.next(), maxOffset: 4_000), FaultPlan.random(seed: random.next(), maxOffset: 4_000))
        }
        world.startAll()
        for _ in 0..<60 {
            switch random.next(in: 0...19) {
            case 0:
                world.restartServer()
            case 1, 2:
                world.cutLink(random.next(in: 0...1))
            default:
                var changes: [Change] = []
                for _ in 0..<random.next(in: 1...5) {
                    let key = agentKey("agent-\(random.next(in: 0...11))")
                    switch random.next(in: 0...9) {
                    case 0, 1, 2: changes.append(.delete(key))
                    case 3: changes.append(.event(name: "agent.finished", data: ["n": .int(Int64(random.next(in: 0...9)))], tsMs: 0))
                    default:
                        let text = String(repeating: "x", count: random.next(in: 0...300))
                        changes.append(.put(key, data: ["status": .int(Int64(random.next(in: 0...3))), "text": .string(text)]))
                    }
                }
                world.publish(changes)
            }
            world.run(for: Int64(random.next(in: 0...3_000)))
        }
        // The faults stop. Each client must arrive at the newest state.
        world.plans = { _ in (.none, .none) }
        world.cutLink(0)
        world.cutLink(1)
        let arrived = world.run(
            until: { (0..<2).allSatisfy { world.isCurrent($0) && world.clients[$0].state == .live } }, limit: 300_000)
        return (world, arrived)
    }

    /// F5. The replica always equals a state of the store (`SimWorld` checks each update against the store history),
    /// and it arrives at the newest state when the faults stop. A failure names its seed.
    @Test("with random ops and link faults the replica equals the store")
    func syncProperty() async {
        await forEachSeed(propertySeeds(1_000)) { seed in self.syncProperty(seed: seed) }
    }

    /// One seed of `syncProperty`.
    private func syncProperty(seed: Int) {
        let result = faultScenario(seed: seed)
        #expect(result.arrived, "seed \(seed): the replica did not arrive at the state of the store")
    }

    @Test("the fault scenario of the property test meets each kind of fault and each kind of sync")
    func syncPropertyCoverage() {
        var ends: [String: Int] = [:]
        var causes: [ReplicaUpdate.Cause: Int] = [:]
        var dials = 0
        for seed in 0..<60 {
            let world = faultScenario(seed: seed).world
            for client in world.clients {
                dials += client.connects
                for update in client.updates { causes[update.cause, default: 0] += 1 }
                for status in client.statuses.uniqued() where status.state == .backoff {
                    switch status.lastEnd {
                    case .heartbeatTimeout: ends["heartbeat", default: 0] += 1
                    case .handshakeTimeout: ends["handshake", default: 0] += 1
                    case .closedByPeer: ends["closed", default: 0] += 1
                    case .suspectTimeout: ends["suspect", default: 0] += 1
                    case .protocolError: ends["protocol", default: 0] += 1
                    default: ends["other", default: 0] += 1
                    }
                }
            }
        }
        print("sync property coverage, 60 seeds: dials \(dials), link ends \(ends.sorted { $0.key < $1.key }), updates \(causes)")
        // A stall ends at the dead time or at the handshake timeout. A close at a byte ends as "closed".
        #expect(ends["heartbeat", default: 0] > 10)
        #expect(ends["handshake", default: 0] > 10)
        #expect(ends["closed", default: 0] > 100)
        // A fault of the transport is never a protocol error: the bytes that arrive are always correct.
        #expect(ends["protocol", default: 0] == 0)
        #expect(causes[.snapshot, default: 0] > 100)
        #expect(causes[.resume, default: 0] > 100)
        #expect(causes[.live, default: 0] > 1_000)
    }
}

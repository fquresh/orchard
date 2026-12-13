import OrchCore
import Testing

/// The link state machine of the client, with a virtual clock. No test here sleeps.
@Suite("Link state machine")
struct LinkMachineTests {
    @Test("a dial goes through connecting, handshaking and syncing to live")
    func path() {
        let world = SimWorld()
        #expect(world.clients[0].state == .disabled)
        world.start()
        world.settle()
        #expect(world.clients[0].statuses.map(\.state).uniqued() == [.connecting, .handshaking, .syncing, .live])
        let status = world.clients[0].session.status
        #expect(status.daemon?.epoch == "epoch-1")
        #expect(status.features == OrchProtocol.Feature.all)
        #expect(status.canCommand)
        #expect(status.attempt == 0)
        #expect(world.clients[0].connects == 1)
        #expect(world.hub.clientCount == 1)
    }

    @Test("the client pings each 5 s, and the status gives the age of the last pong")
    func pingCadence() {
        let world = SimWorld()
        world.start()
        world.run(for: 4_999)
        #expect(world.clients[0].session.status.lastPongAt == nil)
        world.run(for: 1)
        #expect(world.clients[0].session.status.lastPongAt == Instant(milliseconds: 5_000))
        #expect(world.clients[0].session.status.roundTripMs == 0)
        world.run(for: 57_000)
        let status = world.clients[0].session.status
        #expect(status.state == .live)
        #expect(status.lastPongAt == Instant(milliseconds: 60_000))
        #expect(status.pongAge(now: world.now) == 2_000)
        #expect(world.clients[0].connects == 1)
    }

    @Test("with no frame the link is stale at 10 s and dead at 15 s")
    func staleAndDead() {
        let world = SimWorld()
        world.start()
        world.settle()
        #expect(world.clients[0].state == .live)
        // A half-open link: no byte arrives and no close arrives.
        world.clients[0].frozen = true
        world.run(for: 9_999)
        #expect(world.clients[0].state == .live)
        world.run(for: 1)
        #expect(world.clients[0].state == .stale)
        #expect(!world.clients[0].session.status.canCommand)
        world.run(for: 4_999)
        #expect(world.clients[0].state == .stale)
        world.run(for: 1)
        #expect(world.clients[0].state == .backoff)
        #expect(world.clients[0].session.status.lastEnd == .heartbeatTimeout)
    }

    @Test("a frame in the state stale gives live again")
    func staleRecovers() {
        let world = SimWorld()
        world.start()
        world.settle()
        world.clients[0].frozen = true
        world.run(for: 12_000)
        #expect(world.clients[0].state == .stale)
        world.clients[0].frozen = false
        world.settle()
        #expect(world.clients[0].state == .live)
        #expect(world.clients[0].connects == 1)
    }

    @Test("the daemon drops a client that sends no frame for 15 s")
    func daemonDropsSilentClient() {
        let world = SimWorld()
        world.start()
        world.settle()
        world.clients[0].frozen = true
        world.run(for: 14_999)
        #expect(world.hub.clientCount == 1)
        world.run(for: 1)
        #expect(world.hub.clientCount == 0)
        #expect(world.hubCloses.count == 1)
    }

    @Test("the handshake timeout is 5 s")
    func handshakeTimeout() {
        let world = SimWorld()
        // The daemon accepts the connection and then no byte moves.
        world.clients[0].frozen = true
        world.start()
        #expect(world.clients[0].state == .handshaking)
        world.run(for: 4_999)
        #expect(world.clients[0].state == .handshaking)
        #expect(world.hub.pendingHandshakeCount == 1)
        world.run(for: 1)
        #expect(world.clients[0].state == .backoff)
        #expect(world.clients[0].session.status.lastEnd == .handshakeTimeout)
        // The daemon also drops a connection with no hello after 5 s.
        #expect(world.hubCloses.count == 1)
    }

    @Test("the connect timeout is 5 s")
    func connectTimeout() {
        let world = SimWorld()
        world.serverMode = .silent
        world.start()
        world.run(for: 4_999)
        #expect(world.clients[0].state == .connecting)
        world.run(for: 1)
        #expect(world.clients[0].state == .backoff)
        #expect(world.clients[0].session.status.lastEnd == .connectTimeout)
    }

    @Test("the backoff is a random time from 0 to a ceiling of 0.5, 1, 2, 4, 8, 10, 10 s")
    func backoffRangeAndCap() {
        let ceilings: [Int64] = [500, 1_000, 2_000, 4_000, 8_000, 10_000, 10_000, 10_000, 10_000]
        var smallest = [Int64](repeating: .max, count: ceilings.count)
        var largest = [Int64](repeating: .min, count: ceilings.count)
        for seed in 0..<300 {
            let world = SimWorld(seed: UInt64(seed))
            world.serverMode = .unreachable
            world.start()
            for _ in ceilings.indices.dropFirst() {
                let dials = world.clients[0].connects
                world.run(until: { world.clients[0].connects > dials })
            }
            let waits = world.clients[0].statuses.filter { $0.state == .backoff }
            // A wait of 0 ms gives two dials at one time, so one more wait can be present.
            #expect(waits.count >= ceilings.count, "seed \(seed)")
            for (index, status) in waits.enumerated() where index < ceilings.count {
                let delay = (status.nextDialAt ?? status.since) - status.since
                #expect(delay >= 0 && delay <= ceilings[index], "seed \(seed): wait \(index) is \(delay) ms")
                #expect(status.attempt == index + 1)
                smallest[index] = min(smallest[index], delay)
                largest[index] = max(largest[index], delay)
            }
        }
        // Full jitter: the waits use the complete range below the ceiling.
        for index in ceilings.indices {
            #expect(smallest[index] < ceilings[index] / 10, "wait \(index)")
            #expect(largest[index] > ceilings[index] * 9 / 10, "wait \(index)")
        }
    }

    @Test("a wake trigger skips the backoff one time and sets the attempt counter to 0")
    func wakeSkipsBackoff() {
        let world = SimWorld(seed: 7)
        world.serverMode = .unreachable
        world.start()
        // Fail until a long wait is ahead.
        world.run(until: {
            guard let wait = world.lastBackoff(), world.clients[0].state == .backoff else { return false }
            return wait.attempt >= 6 && (wait.nextDialAt ?? world.now) - world.now >= 3_000
        })
        let dials = world.clients[0].connects
        world.serverMode = .up
        world.trigger(.wake)
        #expect(world.clients[0].connects == dials + 1)
        world.settle()
        #expect(world.clients[0].state == .live)
        #expect(world.clients[0].session.status.attempt == 0)
    }

    @Test("one triggered dial runs in each second; a second trigger is not lost")
    func triggerDebounce() {
        let world = SimWorld()
        world.serverMode = .down
        world.start()
        // Each dial is refused for 30 s: the link uses the slow cadence of 60 s.
        world.run(for: 45_000)
        let wait = world.lastBackoff()
        #expect((wait?.nextDialAt ?? world.now) - (wait?.since ?? world.now) == 60_000)
        let dials = world.clients[0].connects
        world.trigger(.pathSatisfied)
        #expect(world.clients[0].connects == dials + 1)
        world.run(for: 100)
        world.trigger(.userRetry)
        #expect(world.clients[0].connects == dials + 1)
        world.run(for: 200)
        world.trigger(.peerOnline)
        world.run(for: 699)
        #expect(world.clients[0].connects == dials + 1)
        world.run(for: 1)
        #expect(world.clients[0].connects == dials + 2)
        // The moved dial was the triggered dial of this second.
        world.run(for: 500)
        world.trigger(.wake)
        #expect(world.clients[0].connects == dials + 2)
        world.run(for: 500)
        #expect(world.clients[0].connects == dials + 3)
    }

    @Test("the slow cadence of 60 s: refused dials for 30 s, a reject, an offline peer")
    func slowCadence() {
        let refused = SimWorld()
        refused.serverMode = .down
        refused.start()
        refused.run(for: 29_000)
        var wait = refused.lastBackoff()
        #expect((wait?.nextDialAt ?? refused.now) - (wait?.since ?? refused.now) <= 10_000)
        refused.run(until: { (refused.lastBackoff()?.since ?? .zero) >= Instant(milliseconds: 30_000) })
        wait = refused.lastBackoff()
        #expect((wait?.nextDialAt ?? refused.now) - (wait?.since ?? refused.now) == 60_000)
        // A dial that fails for another reason ends the refusal time.
        refused.serverMode = .unreachable
        refused.run(until: { refused.lastBackoff()?.lastEnd == .connectFailed(refused: false) })
        wait = refused.lastBackoff()
        #expect((wait?.nextDialAt ?? refused.now) - (wait?.since ?? refused.now) <= 10_000)

        let rejected = SimWorld()
        rejected.clients[0].verdict = .notReady(msg: "the daemon starts")
        rejected.start()
        rejected.settle()
        wait = rejected.lastBackoff()
        #expect(wait?.lastEnd == .rejected(Reject(code: .notReady, msg: "the daemon starts")))
        #expect((wait?.nextDialAt ?? rejected.now) - (wait?.since ?? rejected.now) == 60_000)

        let offline = SimWorld()
        offline.serverMode = .unreachable
        offline.setPeerOnline(false)
        offline.start()
        wait = offline.lastBackoff()
        #expect((wait?.nextDialAt ?? offline.now) - (wait?.since ?? offline.now) == 60_000)
        // The peer comes online: this is a dial trigger.
        offline.serverMode = .up
        offline.run(for: 2_000)
        offline.setPeerOnline(true)
        offline.settle()
        #expect(offline.clients[0].state == .live)
    }

    @Test("sleep: the client says bye, stops each timer, and dials at wake")
    func sleepAndWake() {
        let world = SimWorld()
        world.start()
        world.settle()
        world.run(for: 1_000)
        world.willSleep()
        world.settle()
        #expect(world.clients[0].state == .suspended)
        #expect(world.clients[0].session.status.lastEnd == .sleep)
        #expect(world.clients[0].session.nextDeadline == nil)
        #expect(world.hub.clientCount == 0)
        #expect(world.hubLogs.contains { $0.contains("sleep") })
        world.run(for: 3_600_000)
        world.trigger(.pathSatisfied)
        #expect(world.clients[0].connects == 1)
        world.trigger(.wake)
        world.settle()
        #expect(world.clients[0].connects == 2)
        #expect(world.clients[0].state == .live)
    }

    @Test("a wake on an open link starts a suspect check: one ping, and a close after 2 s with no frame")
    func suspectAfterWake() {
        let world = SimWorld()
        world.start()
        world.settle()
        world.run(for: 1_000)
        // The link is fine: the pong ends the check.
        world.trigger(.wake)
        world.run(for: 3_000)
        #expect(world.clients[0].state == .live)
        #expect(world.clients[0].session.status.lastPongAt == Instant(milliseconds: 1_000))
        // The link is half-open: the check ends the link far before the dead time.
        world.clients[0].frozen = true
        world.trigger(.wake)
        world.run(for: 1_999)
        #expect(world.clients[0].state == .live)
        world.run(for: 1)
        #expect(world.clients[0].state == .backoff)
        #expect(world.clients[0].session.status.lastEnd == .suspectTimeout)
    }

    @Test("a command with no ack in 3 s starts a suspect check")
    func suspectAfterCommand() {
        let world = SimWorld()
        world.start()
        world.settle()
        world.clients[0].frozen = true
        #expect({ world.submit(Command(action: CommandAction.agentSeen, target: agentKey("a1")), id: "c1") }() == .accepted)
        world.run(for: 2_999)
        #expect(world.clients[0].state == .live)
        world.run(for: 2_000)
        #expect(world.clients[0].state == .live)
        world.run(for: 1)
        #expect(world.clients[0].state == .backoff)
        #expect(world.clients[0].session.status.lastEnd == .suspectTimeout)
        // The command has no final state yet. The client sends it again on the next link.
        #expect(world.clients[0].outcomes.isEmpty)
        #expect(world.clients[0].session.pendingCommandCount == 1)
    }

    @Test("the attempt counter goes to 0 only after 10 s in the state live")
    func liveReset() {
        let world = SimWorld()
        world.start()
        world.settle()
        for expected in 1...3 {
            world.run(until: { world.clients[0].state == .live })
            world.run(for: 9_999)
            world.cutLink()
            world.settle()
            #expect(world.lastBackoff()?.attempt == expected)
        }
        world.run(until: { world.clients[0].state == .live })
        world.run(for: 10_000)
        world.cutLink()
        world.settle()
        #expect(world.lastBackoff()?.attempt == 1)
        #expect(world.lastBackoff()?.lastEnd == .closedByPeer)
    }

    @Test("after bye shutdown the client dials at once, then with backoff")
    func shutdownDial() {
        let world = SimWorld()
        world.start()
        world.run(for: 20_000)
        world.shutdownServer()
        world.settle()
        // The dial ran at the time of the bye. The daemon is gone, so the next wait is a normal backoff.
        #expect(world.clients[0].connects == 2)
        let waits = world.clients[0].statuses.filter { $0.state == .backoff }
        #expect(waits.count == 2)
        #expect(waits.first?.lastEnd == .bye(Bye(code: .shutdown)))
        #expect(waits.first?.nextDialAt == world.now)
        #expect((waits.last?.nextDialAt ?? world.now) - world.now <= 500)

        // A daemon that accepts and ends at once gets no fast loop.
        let short = SimWorld()
        short.start()
        short.run(for: 1_000)
        short.shutdownServer()
        short.settle()
        #expect(short.clients[0].connects == 1)
        #expect(short.clients[0].state == .backoff)
    }

    @Test("an event of an old link changes nothing")
    func oldLinkEvents() {
        let config = ClientSession.Configuration(client: ClientInfo(name: "test-app", version: "0.1.0", instance: "app-0"), seed: 3)
        var session = ClientSession(configuration: config, now: .zero)
        #expect({ session.start(now: .zero) }().contains(.connect(link: 1)))
        #expect({ session.start(now: .zero) }().isEmpty)
        _ = session.connectFailed(link: 1, refused: false, now: .zero)
        #expect(session.status.state == .backoff)
        let dialAt = session.nextDeadline ?? .zero
        #expect({ session.tick(now: dialAt) }().contains(.connect(link: 2)))
        #expect({ session.connected(link: 1, now: dialAt) }().isEmpty)
        #expect({ session.receive(OrchProtocol.preface, link: 1, now: dialAt) }().isEmpty)
        #expect({ session.linkClosed(link: 1, now: dialAt) }().isEmpty)
        #expect({ session.connectFailed(link: 1, refused: true, now: dialAt) }().isEmpty)
        #expect({ session.nextOutbound(link: 1, now: dialAt) }() == nil)
        #expect(session.status.state == .connecting)
        #expect(!{ session.connected(link: 2, now: dialAt) }().isEmpty)
        #expect(session.status.state == .handshaking)
        #expect({ session.nextOutbound(link: 2, now: dialAt) }()?.starts(with: OrchProtocol.preface) == true)
    }

    @Test("stop disables the link and keeps the replica")
    func stop() {
        let world = SimWorld()
        world.publish([.put(agentKey("a1"), data: ["name": "auth-fixes"])])
        world.start()
        world.settle()
        world.stop()
        world.settle()
        #expect(world.clients[0].state == .disabled)
        #expect(world.clients[0].session.status.lastEnd == .stopped)
        #expect(world.clients[0].session.replica.count == 1)
        #expect(world.clients[0].session.nextDeadline == nil)
        #expect(world.hub.clientCount == 0)
        world.run(for: 100_000)
        #expect(world.clients[0].connects == 1)
        world.start()
        world.settle()
        #expect(world.clients[0].state == .live)
    }

    @Test("the client takes ping_ms and dead_ms from welcome")
    func timingFromWelcome() {
        var timing = Timing.standard
        timing.pingInterval = 100
        timing.deadAfter = 300
        let world = SimWorld(timing: timing)
        world.start()
        world.run(for: 1_000)
        #expect(world.clients[0].session.status.lastPongAt == Instant(milliseconds: 1_000))
        world.clients[0].frozen = true
        world.run(for: 299)
        #expect(world.clients[0].state == .live)
        world.run(for: 1)
        #expect(world.clients[0].state == .backoff)
        #expect(world.clients[0].session.status.lastEnd == .heartbeatTimeout)
    }
}

extension Array where Element: Equatable {
    /// The array with each run of equal neighbors as one element.
    func uniqued() -> [Element] {
        var out: [Element] = []
        for element in self where out.last != element { out.append(element) }
        return out
    }
}

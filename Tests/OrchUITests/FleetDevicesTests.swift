// Several daemons in the app: the connections follow the plan and the system events, the store shows the agents of
// 2 daemons, a stale device leaves the Working count, and a device with no daemon gives no alert.
import Foundation
import OrchCore
import Testing

@testable import OrchUI

/// A link driver that records each call.
@MainActor
final class FakeDriver: FleetLinkDriver {
    let spec: RemoteLinkSpec?
    private(set) var calls: [String] = []

    init(spec: RemoteLinkSpec? = nil) {
        self.spec = spec
    }

    func start() { calls.append("start") }
    func stop() { calls.append("stop") }
    func trigger(_ trigger: DialTrigger) { calls.append("trigger:\(trigger)") }
    func willSleep() { calls.append("willSleep") }
    func setPeerOnline(_ online: Bool) { calls.append("online:\(online)") }
}

@MainActor
@Suite("Fleet connections")
struct FleetConnectionsTests {
    @MainActor
    final class Harness {
        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone))
        let local = FakeDriver()
        var made: [DaemonID: [FakeDriver]] = [:]
        var refreshes = 0
        let connections: FleetConnections

        init() {
            store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
            weak var harness: Harness?
            connections = FleetConnections(store: store) { spec in
                let driver = FakeDriver(spec: spec)
                harness?.made[spec.id, default: []].append(driver)
                return driver
            }
            harness = self
            connections.refreshDiscovery = { [weak self] in self?.refreshes += 1 }
            connections.addLocal(id: .local, driver: local)
        }

        func driver(_ id: DaemonID) -> FakeDriver? { made[id]?.last }
    }

    let worker = TailnetPeer(nodeID: "nW", name: "worker", address: "100.64.0.9", isOnline: true)
    let phone = TailnetPeer(nodeID: "nP", name: "phone", address: "100.64.0.7", isOnline: true)
    var workerID: DaemonID { RemoteLinkPlan.id(nodeID: "nW") }

    @Test("each online peer of the discovery gets one started link and one device in the store")
    func discovery() throws {
        let harness = Harness()
        harness.connections.apply(tailnet: .running([worker, phone]))
        #expect(harness.local.calls == ["start"])
        #expect(harness.driver(workerID)?.calls == ["start"])
        #expect(harness.store.devices.map(\.name) == ["This Mac", "phone", "worker"])
        let model = try #require(harness.store.daemon(workerID))
        #expect(model.isRemote)
        #expect(model.port == OrchProtocol.defaultPort)
        #expect(model.endpoint == "100.64.0.9:23947")
        // The same state again changes nothing.
        harness.connections.apply(tailnet: .running([worker, phone]))
        #expect(harness.made[workerID]?.count == 1)
        #expect(harness.driver(workerID)?.calls == ["start"])
    }

    @Test("a peer that goes offline gets the slow cadence, a peer that leaves loses its link and its device")
    func offlineAndGone() {
        let harness = Harness()
        harness.connections.apply(tailnet: .running([worker, phone]))
        var asleep = worker
        asleep.isOnline = false
        harness.connections.apply(tailnet: .running([asleep, phone]))
        #expect(harness.driver(workerID)?.calls == ["start", "online:false"])
        harness.connections.apply(tailnet: .running([worker, phone]))
        #expect(harness.driver(workerID)?.calls == ["start", "online:false", "online:true"])
        harness.connections.apply(tailnet: .running([phone]))
        #expect(harness.driver(workerID)?.calls.last == "stop")
        #expect(harness.store.daemon(workerID) == nil)
    }

    @Test("a peer with a new address gets a new link")
    func newAddress() {
        let harness = Harness()
        harness.connections.apply(tailnet: .running([worker]))
        var moved = worker
        moved.address = "100.64.0.19"
        harness.connections.apply(tailnet: .running([moved]))
        #expect(harness.made[workerID]?.count == 2)
        #expect(harness.made[workerID]?.first?.calls == ["start", "stop"])
        #expect(harness.store.daemon(workerID)?.endpoint == "100.64.0.19:23947")
    }

    @Test("Tailscale down keeps the links offline and gives one note; a manual host gets a link")
    func tailnetDownAndManual() {
        let harness = Harness()
        harness.connections.apply(tailnet: .running([worker]))
        harness.connections.apply(tailnet: .notRunning("Stopped"))
        #expect(harness.driver(workerID)?.calls == ["start", "online:false"])
        #expect(harness.store.discoveryNote?.contains("Stopped") == true)
        harness.connections.apply(tailnet: .running([worker]))
        #expect(harness.store.discoveryNote == nil)

        harness.store.manualHostsHandler = { [weak connections = harness.connections] in connections?.setManualHosts($0) }
        harness.store.setManualHosts([ManualHost(host: "box", port: 40001)])
        let boxID = DaemonID("host:box:40001")
        #expect(harness.driver(boxID)?.calls == ["start"])
        #expect(harness.store.daemon(boxID)?.endpoint == "box:40001")
        harness.store.setManualHosts([])
        #expect(harness.driver(boxID)?.calls == ["start", "stop"])
        #expect(harness.store.daemon(boxID) == nil)
    }

    @Test("a note of a CLI that is missing shows only when a tailnet link exists")
    func noCLI() {
        let harness = Harness()
        harness.connections.apply(tailnet: .unavailable("no Tailscale CLI"))
        #expect(harness.store.discoveryNote == nil)
        #expect(FleetNotices.banners(for: harness.store).isEmpty)
    }

    @Test("a wake and a path change skip the backoff of each link one time and run the discovery; sleep says bye")
    func systemEvents() {
        let harness = Harness()
        harness.connections.apply(tailnet: .running([worker]))
        harness.connections.handle(.willSleep)
        harness.connections.handle(.didWake)
        harness.connections.handle(.pathChanged(satisfied: false))
        harness.connections.handle(.pathChanged(satisfied: true))
        let expected = ["willSleep", "trigger:wake", "trigger:pathSatisfied"]
        #expect(Array(harness.local.calls.dropFirst()) == expected)
        #expect(Array((harness.driver(workerID)?.calls ?? []).dropFirst()) == expected)
        #expect(harness.refreshes == 2)
        harness.store.retryHandler = { [weak connections = harness.connections] in connections?.retryAll() }
        harness.store.retryNow()
        #expect(harness.local.calls.last == "trigger:userRetry")
        #expect(harness.refreshes == 3)
        harness.connections.stopAll()
        #expect(harness.local.calls.last == "stop")
        #expect(harness.driver(workerID)?.calls.last == "stop")
    }

    @Test("the discovery runs at most one CLI call at a time, and a request during a run gives one more run")
    func discoveryRuns() async {
        let gate = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let reads = Counter()
        var delivered: [TailnetScan] = []
        let discovery = TailnetDiscovery(
            read: {
                await reads.add()
                started.continuation.yield()
                var iterator = gate.stream.makeAsyncIterator()
                _ = await iterator.next()
                return .running([])
            },
            deliver: { delivered.append($0) })
        var startedIterator = started.stream.makeAsyncIterator()
        discovery.refresh()
        _ = await startedIterator.next()
        discovery.refresh()
        discovery.refresh()
        #expect(await reads.value == 1)
        gate.continuation.yield()
        _ = await startedIterator.next()
        gate.continuation.yield()
        while delivered.count < 2 { await Task.yield() }
        #expect(await reads.value == 2)
        #expect(delivered == [.running([]), .running([])])
    }
}

actor Counter {
    private(set) var value = 0
    func add() { value += 1 }
}

@MainActor
@Suite("Fleet of several devices")
struct FleetDevicesTests {
    @Test("2 daemons: the agents of both; one goes stale; it comes back with a new epoch and a new snapshot")
    func twoDaemons() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([
            .put(id: "m-laptop", MachineRecord(host: "laptop.local", hooks: .installed)),
            .put(id: "a1", Fleet.agent("auth-fixes", .working)),
            .put(id: "a2", Fleet.agent("api-tests", .needsInput, substate: .question)),
        ])
        try fleet.worker.publish([
            .put(id: "m-worker", MachineRecord(host: "worker.local", hooks: .installed)),
            .put(id: "w1", Fleet.agent("bench", .working)),
            .put(id: "w2", Fleet.agent("payments", .failed, substate: .crashed)),
            .put(id: "a1", Fleet.agent("same-id", .working)),
        ])
        try fleet.laptopConnect()
        try fleet.workerConnect()
        let store = fleet.store
        #expect(store.agents.count == 5)
        #expect(store.layout.counts.working == 3)
        #expect(store.layout.devices.map(\.label) == ["laptop", "worker"])
        #expect(store.layout.devices.map(\.count) == [2, 3])
        let workerAgent = try #require(store.agent(fleet.key("w1", machine: "m-worker")))
        #expect(!workerAgent.isStale)

        // The worker goes stale: its cards say so, and its working agents leave the Working count.
        let silent: Int64 = 10_000
        store.apply(DaemonBatch(status: fleet.worker.status(.stale, at: 70_000, silentMs: silent)), from: fleet.workerID)
        let worker = try #require(store.daemon(fleet.workerID))
        #expect(worker.link == .stale)
        #expect(workerAgent.isStale)
        #expect(AgentCardContent(workerAgent).isStale)
        #expect(AgentCardContent(workerAgent).asOfMs == FleetFixtures.nowMs - silent)
        #expect(store.layout.counts.working == 1)
        #expect(store.layout.counts.staleWorking == 2)
        #expect(store.layout.counts.stale == 3)
        #expect(store.layout.counts.failed == 1)
        #expect(store.layout.counts.total == 5)
        #expect(CountStrip.staleNote(store.layout.counts)?.contains("2 agents") == true)
        let laptopAgent = try #require(store.agent(fleet.key("a1")))
        #expect(!laptopAgent.isStale)

        // The worker daemon starts again: a new epoch, a new snapshot. An agent that is gone leaves; the rest is live.
        fleet.worker.disconnect()
        fleet.worker.restart()
        try fleet.worker.publish([
            .put(id: "m-worker", MachineRecord(host: "worker.local", hooks: .installed)),
            .put(id: "w1", Fleet.agent("bench", .ready, substate: .turnEnded)),
        ])
        let update = try fleet.worker.sync()
        #expect(update.cause == .snapshot)
        store.apply(DaemonBatch(status: fleet.worker.status(.live), updates: [update]), from: fleet.workerID)
        #expect(worker.link == .live)
        #expect(worker.dataAsOfMs == nil)
        #expect(store.agents.count == 3)
        #expect(store.agent(fleet.key("w2", machine: "m-worker")) == nil)
        #expect(workerAgent.record.state == .ready)
        #expect(!workerAgent.isStale)
        #expect(store.layout.counts.working == 1)
        #expect(store.layout.counts.stale == 0)
    }

    @Test("the device scope selects one link, so 2 devices with one name stay apart")
    func sameName() throws {
        var fleet = Fleet()
        let twinID = DaemonID("twin")
        fleet.store.addDaemon(id: twinID, endpoint: "twin:23947", fallbackName: "twin", port: OrchProtocol.defaultPort)
        var twin = FixtureDaemon(machineID: "m-twin")
        try twin.publish([.put(id: "m-twin", MachineRecord(host: "worker.local")), .put(id: "t1", Fleet.agent("t"))])
        fleet.store.apply(DaemonBatch(status: twin.status(.live), updates: [try twin.sync()]), from: twinID)
        try fleet.worker.publish([.put(id: "m-worker", MachineRecord(host: "worker.local")), .put(id: "w1", Fleet.agent("w"))])
        try fleet.workerConnect()
        #expect(fleet.store.layout.devices.map(\.label) == ["worker", "worker"])
        fleet.store.scope = .device(twinID)
        #expect(fleet.store.layout.ordered == [AgentKey(machine: "m-twin", id: "t1")])
        #expect(FleetWindowView.title(for: fleet.store.filter.scope, deviceName: fleet.store.daemon) == "worker")
        // A device that leaves the store also leaves the scope.
        fleet.store.removeDaemon(id: twinID)
        #expect(fleet.store.filter.scope == .all)
    }

    @Test("the link state: a refused dial says no daemon, a reject says not allowed, a silent peer says unreachable")
    func linkStates() {
        let at = Instant(milliseconds: 1_000)
        func state(_ link: LinkState, _ end: LinkEndReason?, wasLive: Bool = false) -> FleetLinkState {
            FleetLinkState(status: LinkStatus(state: link, since: at, lastEnd: end), wasLive: wasLive)
        }
        let forbidden = LinkEndReason.rejected(Reject(code: .forbidden, msg: "node not in allowed_nodes"))
        let version = LinkEndReason.rejected(Reject(code: .version))
        let busy = LinkEndReason.rejected(Reject(code: .busy))
        // The word holds through each round of dial and backoff.
        for link in [LinkState.backoff, .connecting, .handshaking] {
            #expect(state(link, .connectFailed(refused: true)) == .noDaemon)
            #expect(state(link, forbidden) == .notAllowed)
            #expect(state(link, version) == .notAllowed)
            #expect(state(link, .connectTimeout) == .unreachable)
            #expect(state(link, .handshakeTimeout) == .unreachable)
        }
        // After a live time a timeout is a reconnect, and a refused dial still says no daemon.
        #expect(state(.backoff, .connectTimeout, wasLive: true) == .reconnecting)
        #expect(state(.backoff, .connectFailed(refused: true), wasLive: true) == .noDaemon)
        #expect(state(.backoff, busy) == .reconnecting)
        #expect(state(.connecting, nil) == .connecting)
        #expect(state(.syncing, forbidden) == .connecting)
        #expect(state(.live, forbidden) == .live)
        #expect(FleetLinkState.notAllowed.detail(end: version, port: 23947).contains("protocol version"))
        #expect(FleetLinkState.notAllowed.detail(end: forbidden, port: 23947).contains("allowed_nodes"))
        #expect(FleetLinkState.noDaemon.detail(end: nil, port: 23947).contains("23947"))
        #expect(FleetLinkState.allCases.allSatisfy { !$0.label.isEmpty && !$0.symbol.isEmpty })
    }

    @Test("a remote device with no daemon, no permission or no answer gives no banner and stays out of the online count")
    func silentPeers() throws {
        let store = try FleetFixtures.store(for: .staleDevice)
        let banners = FleetNotices.banners(for: store)
        #expect(banners.map(\.daemon) == [FleetFixtures.worker.daemon])
        #expect(store.devices.map(\.link) == [.live, .notAllowed, .noDaemon, .stale])
        #expect(store.fleetDevices.count == 2)
        let phone = try #require(store.daemon(DaemonID("tailnet:n-phone")))
        store.scope = .device(phone.id)
        let empty = try #require(FleetNotices.emptyState(for: store))
        #expect(empty.title == "No daemon on phone")
        #expect(empty.message.contains("23947"))
    }

    @Test("a device that lost its daemon after a live time keeps its banner, its data and its place in the count")
    func lostDaemon() throws {
        var fleet = Fleet()
        try fleet.worker.publish([.put(id: "m-worker", MachineRecord(host: "worker.local")), .put(id: "w1", Fleet.agent("w"))])
        try fleet.workerConnect()
        let refused = fleet.worker.status(.backoff, at: 80_000, lastEnd: .connectFailed(refused: true))
        fleet.store.apply(DaemonBatch(status: refused), from: fleet.workerID)
        let worker = try #require(fleet.store.daemon(fleet.workerID))
        #expect(worker.link == .noDaemon)
        #expect(worker.lastEnd == .connectFailed(refused: true))
        #expect(fleet.store.agents.allSatisfy { $0.isStale })
        #expect(FleetNotices.banners(for: fleet.store).contains { $0.daemon == fleet.workerID })
    }

    @Test("the plan and the fixtures of the 2 new pictures hold the expected devices")
    func pictures() throws {
        let two = try FleetFixtures.store(for: .twoDevices)
        #expect(two.devices.map(\.link) == [.live, .live])
        #expect(FleetNotices.banners(for: two).isEmpty)
        #expect(two.layout.counts.working == 4)
        let stale = try FleetFixtures.store(for: .staleDevice)
        #expect(stale.layout.counts.working == 2)
        #expect(stale.layout.counts.staleWorking == 2)
    }
}

@Suite("Frame driver")
struct FrameDriverTests {
    @MainActor
    @Test("a burst of batches from another thread reaches the store in few frames, in order, and nothing after cancel")
    func coalesce() async throws {
        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone))
        let daemon = store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
        let coalescer = store.frames.makeCoalescer(for: .local)
        let at = Instant(milliseconds: 1)
        // The link task submits off the main actor.
        await Task.detached {
            for step in 0..<200 {
                let state: LinkState = step == 199 ? .live : .syncing
                coalescer.submit(DaemonBatch(status: LinkStatus(state: state, since: at, attempt: step)))
            }
        }.value
        // A bound that only detects a hang: one frame takes 8 ms.
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(120))
        while daemon.link != .live, clock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        #expect(daemon.link == .live)
        #expect(store.frames.frameCount >= 1)
        #expect(store.frames.frameCount < 200)
        store.frames.remove(coalescer)
        let frames = store.frames.frameCount
        coalescer.submit(DaemonBatch(status: LinkStatus(state: .stale, since: at)))
        try await Task.sleep(for: .milliseconds(60))
        #expect(store.frames.frameCount == frames)
        #expect(daemon.link == .live)
    }

    @MainActor
    @Test("constant display updates apply on a steady beat of at most 4 each second, with the last value")
    func throttle() throws {
        // The test body never awaits, so no timer of the driver runs inside it.
        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone))
        _ = store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
        let coalescer = store.frames.makeCoalescer(for: .local)
        var laptop = FixtureDaemon(machineID: "m-laptop")
        var record = Fleet.agent("docs", activity: "Step 0")
        try laptop.publish([.put(id: "a1", record)])
        coalescer.submit(DaemonBatch(status: laptop.status(.live), updates: [try laptop.sync()]))
        let start: TimeInterval = 1_000
        store.frames.frame(now: start)
        let agent = try #require(store.agent(AgentKey(machine: "m-laptop", id: "a1")))
        // One update each 50 ms for 2 s, and one display frame each 50 ms.
        let tick: TimeInterval = 0.05
        var appliedAt: [TimeInterval] = []
        for step in 1...40 {
            record.activity = "Step \(step)"
            if let update = try laptop.publish([.put(id: "a1", record)]) { coalescer.submit(DaemonBatch(updates: [update])) }
            let before = store.frames.frameCount
            let now = start + Double(step) * tick
            store.frames.frame(now: now)
            if store.frames.frameCount > before {
                appliedAt.append(now)
                // Each apply shows the newest value: no update starves.
                #expect(agent.card.activity == "Step \(step)")
            }
        }
        // 2 s at 4 applies each second.
        #expect(appliedAt.count >= 7 && appliedAt.count <= 8)
        for (earlier, later) in zip(appliedAt, appliedAt.dropFirst()) {
            #expect(later - earlier >= FleetFrameDriver.displayInterval - 0.001)
        }
    }

    @MainActor
    @Test("a clock tick while a batch waits joins the apply of that batch")
    func tickJoinsApply() throws {
        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone))
        _ = store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
        let coalescer = store.frames.makeCoalescer(for: .local)
        var laptop = FixtureDaemon(machineID: "m-laptop")
        var record = Fleet.agent("docs", activity: "Step 0")
        try laptop.publish([.put(id: "a1", record)])
        coalescer.submit(DaemonBatch(status: laptop.status(.live), updates: [try laptop.sync()]))
        let start: TimeInterval = 1_000
        store.frames.frame(now: start)

        // No batch waits: the tick sets the clock at once.
        store.frames.tick(nowMs: FleetFixtures.nowMs + 1_000)
        #expect(store.clock.nowMs == FleetFixtures.nowMs + 1_000)

        // A display batch waits for the end of the interval. The tick waits with it.
        record.activity = "Step 1"
        if let update = try laptop.publish([.put(id: "a1", record)]) { coalescer.submit(DaemonBatch(updates: [update])) }
        store.frames.frame(now: start + 0.1)
        store.frames.tick(nowMs: FleetFixtures.nowMs + 2_000)
        #expect(store.clock.nowMs == FleetFixtures.nowMs + 1_000)
        store.frames.frame(now: start + FleetFrameDriver.displayInterval)
        #expect(store.clock.nowMs == FleetFixtures.nowMs + 2_000)
        #expect(store.agent(AgentKey(machine: "m-laptop", id: "a1"))?.card.activity == "Step 1")
    }

    @MainActor
    @Test("the agents of many batches apply in one frame, and a text change does not build the layout again")
    func oneFrame() throws {
        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone))
        _ = store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
        let coalescer = store.frames.makeCoalescer(for: .local)
        var laptop = FixtureDaemon(machineID: "m-laptop")
        var record = Fleet.agent("docs", activity: "Editing a.swift")
        try laptop.publish([.put(id: "a1", record)])
        coalescer.submit(DaemonBatch(status: laptop.status(.live), updates: [try laptop.sync()]))
        for step in 2..<20 {
            record.activity = "Editing file \(step).swift"
            if let update = try laptop.publish([.put(id: "a1", record)]) {
                coalescer.submit(DaemonBatch(updates: [update]))
            }
        }
        let start: TimeInterval = 1_000
        store.frames.frame(now: start)
        #expect(store.frames.frameCount == 1)
        let agent = try #require(store.agent(AgentKey(machine: "m-laptop", id: "a1")))
        #expect(agent.card.activity == "Editing file 19.swift")
        let layout = store.layout

        // A change of display fields only waits for the end of the display interval.
        record.activity = "Reading b.swift"
        if let update = try laptop.publish([.put(id: "a1", record)]) { coalescer.submit(DaemonBatch(updates: [update])) }
        store.frames.frame(now: start + 0.1)
        #expect(store.frames.frameCount == 1)
        #expect(agent.card.activity == "Editing file 19.swift")
        store.frames.frame(now: start + FleetFrameDriver.displayInterval)
        #expect(store.frames.frameCount == 2)
        #expect(agent.card.activity == "Reading b.swift")
        // A text change does not build the layout again.
        #expect(store.layout == layout)

        // A state change is urgent: it applies on the next frame, with no wait.
        record.state = .ready
        record.substate = .turnEnded
        if let update = try laptop.publish([.put(id: "a1", record)]) { coalescer.submit(DaemonBatch(updates: [update])) }
        store.frames.frame(now: start + FleetFrameDriver.displayInterval + 0.01)
        #expect(store.frames.frameCount == 3)
        #expect(agent.card.state == .ready)
        #expect(store.layout != layout)

        // An empty frame changes nothing.
        store.frames.frame(now: start + 10)
        #expect(store.frames.frameCount == 3)
    }
}

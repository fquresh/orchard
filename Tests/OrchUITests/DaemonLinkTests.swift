// The link of the store to a real daemon: a DaemonServer on a unix socket in a temporary directory,
// a DaemonLink with a real DaemonClient, and the FleetStore. This is a loopback test on the real clock.
import Foundation
import OrchCore
import OrchTransport
import Testing

@testable import OrchUI

/// The longest wait of one step. Alone, a step needs a few ms. The bound only detects a hang.
/// Reason: these tests run on the real clock in the parallel pass of `scripts/test.sh`. There, the CPU-bound
/// core suites hold the shared task pool, and a step took more than 20 s (measured on 2026-12-10).
/// The real-time pass of `test.sh` is the right place for these tests.
private let waitBound: Duration = .seconds(120)

/// Waits until the condition holds, and checks it each 5 ms. It records an issue after `waitBound`.
/// A loopback test has no virtual clock, so this bounded wait is its only wait.
@MainActor
@discardableResult
private func waitUntil(
    _ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: waitBound)
    while clock.now < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("no success in \(waitBound): \(what)", sourceLocation: sourceLocation)
    return false
}

/// A daemon on a unix socket in a new temporary directory.
private struct TestDaemon {
    let directory: String
    let socket: String
    let server: DaemonServer
    let listener: NIOListener

    /// A new temp directory with a short name: the path of a unix socket has a limit of 103 bytes.
    static func makeDirectory() throws -> String {
        let name = "orch-ui-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        return directory
    }

    static func start(machineID: String = FleetFixtures.laptop.machineID, in folder: String? = nil) async throws
        -> TestDaemon
    {
        let directory = try folder ?? makeDirectory()
        let socket = directory + "/d.sock"
        let info = DaemonInfo(
            version: "0.1.0", machineID: machineID, epoch: UUID().uuidString, os: "macOS 26.5",
            startedMs: FleetFixtures.nowMs)
        let server = DaemonServer(
            configuration: ServerHub.Configuration(daemon: info),
            handlers: DaemonServer.Handlers(command: { _ in .rejected(code: "unsupported") }))
        let listener = try await NIOListener.bind(.unixSocket(path: socket))
        Task { await server.serve(listener) }
        return TestDaemon(directory: directory, socket: socket, server: server, listener: listener)
    }

    /// A daemon on TCP 127.0.0.1 with a port that the system picks. The authorizer decides on each peer.
    static func startTCP(
        machineID: String = FleetFixtures.worker.machineID,
        authorize: @escaping @Sendable (LinkPeer) async -> Authorization = DaemonServer.Handlers.unixSocketOnly
    ) async throws -> (daemon: TestDaemon, port: Int) {
        let info = DaemonInfo(
            version: "0.1.0", machineID: machineID, epoch: UUID().uuidString, os: "macOS 26.5",
            startedMs: FleetFixtures.nowMs)
        let server = DaemonServer(
            configuration: ServerHub.Configuration(daemon: info),
            handlers: DaemonServer.Handlers(authorize: authorize, command: { _ in .rejected(code: "unsupported") }))
        let listener = try await NIOListener.bind(.tcp(host: "127.0.0.1", port: 0))
        let port = try #require(listener.port)
        Task { await server.serve(listener) }
        return (TestDaemon(directory: "", socket: "", server: server, listener: listener), port)
    }

    func shutdown() async {
        await server.shutdown()
        await listener.close()
    }

    func remove() {
        guard !directory.isEmpty else { return }
        try? FileManager.default.removeItem(atPath: directory)
    }
}

@MainActor
@Suite("DaemonLink")
struct DaemonLinkTests {
    private func makeStore() -> FleetStore {
        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone))
        store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
        return store
    }

    @Test("the store shows the agents of a real daemon, follows its changes, and marks its data old when it stops")
    func liveDaemon() async throws {
        let daemon = try await TestDaemon.start()
        defer { daemon.remove() }
        let machine = FleetFixtures.laptop
        let changes = FleetFixtures.changes(for: .twentyAgents, machine: machine)
        await daemon.server.publish(changes)
        let expected = FleetFixtures.agents(for: .twentyAgents).filter { $0.daemon == machine.daemon }.count
        #expect(expected > 0)

        let store = makeStore()
        let link = DaemonLink(id: .local, socketPath: daemon.socket, version: "0.1.0", instance: "test-app", store: store)
        link.start()
        defer { link.stop() }
        let model = try #require(store.daemon(.local))

        // Connect: a snapshot with each agent, the machine name, and a live link.
        await waitUntil("a live link with each agent") { model.link == .live && store.agents.count == expected }
        #expect(model.machineID == machine.machineID)
        #expect(model.name == Format.shortHost(machine.host))
        #expect(store.agents.allSatisfy { $0.key.machine == machine.machineID && !$0.isStale })
        #expect(store.layout.counts.total == expected)

        // A live change of one agent, a new agent, and a removed agent.
        let first = try #require(store.agents.first)
        var record = first.record
        record.state = .failed
        record.substate = .crashed
        let gone = try #require(store.agents.last { $0 !== first })
        let goneID = gone.key.id
        await daemon.server.publish([
            .put(id: first.key.id, record),
            .put(id: "new-agent", AgentRecord(title: "new-agent", harness: "claude-code", state: .working)),
            .delete(EntityKey(kind: EntityKind.agent, id: goneID)),
        ])
        await waitUntil("the live change") {
            first.record.state == .failed && store.agent(AgentKey(machine: machine.machineID, id: "new-agent")) != nil
                && store.agent(AgentKey(machine: machine.machineID, id: goneID)) == nil
        }
        #expect(store.agents.count == expected)
        #expect(store.layout.needsAttention.contains(first.key))

        // The daemon stops: the agents stay, and each of them shows as old.
        await daemon.shutdown()
        await waitUntil("a link that is not live") { !model.link.isLive }
        #expect(store.agents.count == expected)
        #expect(store.agents.allSatisfy { $0.isStale })
        #expect(model.dataAsOfMs != nil)
    }

    @Test("no daemon on the socket: the link says so, and the fleet is empty")
    func noDaemon() async throws {
        let name = "orch-ui-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let store = makeStore()
        let link = DaemonLink(id: .local, socketPath: directory + "/none.sock", version: "0.1.0", instance: "test-app", store: store)
        link.start()
        defer { link.stop() }
        let model = try #require(store.daemon(.local))
        await waitUntil("the state no daemon") { model.link == .noDaemon }
        #expect(store.agents.isEmpty)
        #expect(FleetNotices.emptyState(for: store)?.title == "No daemon on this Mac")
    }

    @Test("the session of the app: no daemon first, then Retry Now (and Cmd+R) finds the daemon that started (FUN-01)")
    func sessionRetry() async throws {
        let directory = try TestDaemon.makeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let suite = "orch-ui-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let session = FleetSession(
            environment: ["ORCHARD_SOCKET": directory + "/d.sock"], home: "/home/tester", defaults: defaults)
        let model = try #require(session.store.daemon(.local))
        // Before start, no attempt runs. The state is connecting, and start begins the attempt at once.
        session.start()
        defer { session.stop() }
        await waitUntil("the state no daemon") { model.link == .noDaemon }

        let daemon = try await TestDaemon.start(in: directory)
        defer { daemon.remove() }
        await daemon.server.publish(FleetFixtures.changes(for: .twentyAgents, machine: FleetFixtures.laptop))
        let expected = FleetFixtures.agents(for: .twentyAgents).filter { $0.daemon == .local }.count
        session.store.retryNow()
        await waitUntil("a live link with each agent") { model.link == .live && session.store.agents.count == expected }
        #expect(FleetNotices.emptyState(for: session.store) == nil)

        session.stop()
        await daemon.shutdown()
    }

    @Test("the first batch and a batch with lost updates carry the whole replica")
    func batchContent() {
        let status = FixtureDaemon(machineID: "m1").status(.live)
        let replica = Replica()
        // An empty replica gives an empty content, so the store removes what it had.
        let first = DaemonLink.batch(
            replica: replica, updates: [], updatesLost: false, status: status, isFirst: true)
        #expect(first.content == [])
        #expect(first.status == status)
        let lost = DaemonLink.batch(
            replica: replica, updates: [], updatesLost: true, status: status, isFirst: false)
        #expect(lost.content == [])
        let normal = DaemonLink.batch(
            replica: replica, updates: [], updatesLost: false, status: status, isFirst: false)
        #expect(normal.content == nil)
    }

    @Test("a content replaces the entities of the link: an absent agent goes, each other one stays the same object")
    func contentReplaces() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one")), .put(id: "a2", Fleet.agent("two"))])
        try fleet.laptopConnect()
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        try fleet.laptop.publish([.delete(kind: EntityKind.agent, id: "a2"), .put(id: "a3", Fleet.agent("three"))])
        let content = fleet.laptop.store.allEntities
        fleet.store.apply(DaemonBatch(content: content), from: .local)
        #expect(fleet.store.agents.map(\.key.id).sorted() == ["a1", "a3"])
        #expect(fleet.store.agent(fleet.key("a1")) === one)
    }

    /// A store with one remote device on loopback TCP, as the discovery adds it.
    private func remoteLink(port: Int) -> (FleetStore, DaemonLink, DaemonID) {
        let store = makeStore()
        let id = DaemonID("tailnet:n-worker")
        store.addDaemon(id: id, endpoint: "127.0.0.1:\(port)", fallbackName: "worker", port: port)
        let link = DaemonLink(
            id: id, target: .tcp(host: "127.0.0.1", port: port), version: "0.1.0", instance: UUID().uuidString, store: store)
        return (store, link, id)
    }

    @Test("a TCP daemon that refuses this peer shows not allowed, and a TCP daemon that allows it shows its agents")
    func tcpPeer() async throws {
        // The authorizer denies each TCP peer with the reject `forbidden`.
        let (denying, deniedPort) = try await TestDaemon.startTCP()
        let (store, link, id) = remoteLink(port: deniedPort)
        link.start()
        let model = try #require(store.daemon(id))
        await waitUntil("the state not allowed") { model.link == .notAllowed }
        #expect(model.linkDetail.contains("allowed_nodes"))
        #expect(FleetNotices.banners(for: store).isEmpty)
        #expect(!store.fleetDevices.contains { $0.id == id })
        link.stop()
        await denying.shutdown()

        let (allowing, port) = try await TestDaemon.startTCP(authorize: DaemonServer.Handlers.allowAll)
        let machine = FleetFixtures.worker
        await allowing.server.publish(FleetFixtures.changes(for: .twentyAgents, machine: machine))
        let expected = FleetFixtures.agents(for: .twentyAgents).filter { $0.daemon == machine.daemon }.count
        #expect(expected > 0)
        let (liveStore, liveLink, liveID) = remoteLink(port: port)
        liveLink.start()
        let live = try #require(liveStore.daemon(liveID))
        await waitUntil("a live TCP link with each agent") { live.link == .live && liveStore.agents.count == expected }
        #expect(liveStore.agents.allSatisfy { $0.key.machine == machine.machineID && !$0.isStale })
        liveLink.stop()
        await allowing.shutdown()
    }

    @Test("a TCP port with no daemon shows no daemon")
    func tcpNoDaemon() async throws {
        // Bind a port, then close it: a dial to it is refused.
        let (daemon, port) = try await TestDaemon.startTCP()
        await daemon.shutdown()
        let (store, link, id) = remoteLink(port: port)
        link.start()
        defer { link.stop() }
        let model = try #require(store.daemon(id))
        await waitUntil("the state no daemon") { model.link == .noDaemon }
        #expect(model.linkDetail.contains("\(port)"))
        #expect(FleetNotices.banners(for: store).isEmpty)
    }
}

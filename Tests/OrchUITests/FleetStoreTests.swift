// FleetStore: a snapshot, deltas, a resync, a daemon that disappears, 2 daemons with the same agent `id`,
// and data that the app cannot trust. Each update comes from a FixtureDaemon: a real EntityStore and a real Replica.
import Foundation
import OrchCore
import Testing

@testable import OrchUI

/// A store with a fixed clock and one or two synthetic daemons.
@MainActor
struct Fleet {
    let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone))
    var laptop = FixtureDaemon(machineID: "m-laptop")
    var worker = FixtureDaemon(machineID: "m-worker")
    let workerID = DaemonID("worker")

    init() {
        store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
        store.addDaemon(id: workerID, endpoint: "worker:\(OrchProtocol.defaultPort)", fallbackName: "worker")
    }

    static func agent(
        _ title: String, _ state: AgentState = .working, substate: AgentSubstate? = nil, confidence: Confidence = .high,
        ageSeconds: Int64 = 60, worktree: String? = nil, activity: String? = nil
    ) -> AgentRecord {
        AgentRecord(
            title: title, harness: "claude-code", worktree: worktree, state: state, substate: substate,
            confidence: confidence, sinceMs: FleetFixtures.nowMs - ageSeconds * 1_000, activity: activity)
    }

    /// Publishes changes on the laptop and gives the update to the store, as a live link does.
    mutating func laptopPublish(_ changes: [Change]) throws {
        if let update = try laptop.publish(changes) {
            store.apply(DaemonBatch(updates: [update]), from: .local)
        }
    }

    /// Connects the laptop: the status `live` and the sync, in one batch.
    mutating func laptopConnect() throws {
        let update = try laptop.sync()
        store.apply(DaemonBatch(status: laptop.status(.live), updates: [update]), from: .local)
    }

    mutating func workerConnect() throws {
        let update = try worker.sync()
        store.apply(DaemonBatch(status: worker.status(.live), updates: [update]), from: workerID)
    }

    func key(_ id: String, machine: String = "m-laptop") -> AgentKey {
        AgentKey(machine: machine, id: id)
    }
}

@MainActor
@Suite("FleetStore")
struct FleetStoreTests {
    @Test("a snapshot fills the store")
    func snapshot() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([
            .put(id: "m-laptop", MachineRecord(host: "laptop.local", hooks: .installed)),
            .put(id: "wt1", WorktreeRecord(repoRoot: "/Users/dev/src/shop-api", branch: "main", staged: 1, unstaged: 2, untracked: 3)),
            .put(id: "a1", Fleet.agent("auth-fixes", .needsInput, substate: .permission, worktree: "wt1")),
            .put(id: "a2", Fleet.agent("docs-site", .working)),
        ])
        #expect(fleet.store.agents.isEmpty)
        try fleet.laptopConnect()

        #expect(fleet.store.agents.count == 2)
        let daemon = try #require(fleet.store.daemon(.local))
        #expect(daemon.link == .live)
        #expect(daemon.machineID == "m-laptop")
        #expect(daemon.name == "laptop")
        #expect(daemon.daemonVersion == FixtureDaemon.version)
        #expect(daemon.dataAsOfMs == nil)
        let agent = try #require(fleet.store.agent(fleet.key("a1")))
        #expect(agent.title == "auth-fixes")
        #expect(agent.record.state == .needsInput)
        #expect(agent.repoName == "shop-api")
        #expect(agent.branch == "main")
        #expect(agent.changedFiles == 6)
        #expect(!agent.isStale)
        #expect(fleet.store.layout.needsAttention == [fleet.key("a1")])
        #expect(fleet.store.layout.active == [fleet.key("a2")])
        #expect(fleet.store.layout.counts.total == 2)
    }

    @Test("a delta changes one agent, adds one and removes one")
    func deltas() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one")), .put(id: "a2", Fleet.agent("two"))])
        try fleet.laptopConnect()
        let first = try #require(fleet.store.agent(fleet.key("a1")))
        let firstRev = first.rev

        try fleet.laptopPublish([
            .put(id: "a1", Fleet.agent("one", .failed, substate: .api)),
            .put(id: "a3", Fleet.agent("three", .ready)),
            .delete(kind: EntityKind.agent, id: "a2"),
        ])

        // The model object of an agent stays the same object, so a view keeps its identity.
        #expect(fleet.store.agent(fleet.key("a1")) === first)
        #expect(first.record.state == .failed)
        #expect(first.rev > firstRev)
        #expect(fleet.store.agent(fleet.key("a2")) == nil)
        #expect(fleet.store.agent(fleet.key("a3"))?.record.state == .ready)
        #expect(fleet.store.agents.map(\.key.id).sorted() == ["a1", "a3"])
        #expect(fleet.store.layout.needsAttention == [fleet.key("a1")])
        #expect(fleet.store.layout.counts.failed == 1)
        #expect(fleet.store.layout.counts.total == 2)
    }

    @Test("a worktree and an attention item join their agent, in each order of arrival")
    func joins() throws {
        var fleet = Fleet()
        try fleet.laptopConnect()
        // The agent arrives before its worktree.
        try fleet.laptopPublish([.put(id: "a1", Fleet.agent("one", .needsInput, worktree: "wt1"))])
        let agent = try #require(fleet.store.agent(fleet.key("a1")))
        #expect(agent.worktree == nil)
        #expect(agent.repoAndBranch == AgentCardContent.noPlace)
        #expect(fleet.store.layout.repos.map(\.label) == [Format.noRepo])

        try fleet.laptopPublish([
            .put(id: "wt1", WorktreeRecord(repoRoot: "/Users/dev/src/web-app", branch: "docs/site", ahead: 2, behind: 1)),
            .put(id: "att:1", AttentionRecord(agent: "a1", reason: .permission, sinceMs: FleetFixtures.nowMs - 5_000, confidence: .high)),
        ])
        #expect(agent.repoAndBranch == "web-app › docs/site")
        #expect(agent.attention.map(\.id) == ["att:1"])
        #expect(fleet.store.layout.repos.map(\.label) == ["web-app"])
        #expect(fleet.store.layout.branches.map(\.label) == ["docs/site"])

        // A detached head has no branch name.
        try fleet.laptopPublish([.put(id: "wt1", WorktreeRecord(repoRoot: "/Users/dev/src/web-app", branch: nil))])
        #expect(agent.repoAndBranch == "web-app › \(Format.detached)")

        try fleet.laptopPublish([.delete(kind: EntityKind.attention, id: "att:1"), .delete(kind: EntityKind.worktree, id: "wt1")])
        #expect(agent.attention.isEmpty)
        #expect(agent.worktree == nil)
    }

    @Test("a resync after a link loss applies what the app missed")
    func resync() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([
            .put(id: "a1", Fleet.agent("one")), .put(id: "a2", Fleet.agent("two")), .put(id: "a3", Fleet.agent("three")),
        ])
        try fleet.laptopConnect()
        let one = try #require(fleet.store.agent(fleet.key("a1")))

        // The link drops. The daemon changes its state while the app does not listen.
        fleet.laptop.disconnect()
        fleet.store.apply(DaemonBatch(status: fleet.laptop.status(.backoff, lastEnd: .closedByPeer)), from: .local)
        #expect(fleet.store.daemon(.local)?.link == .reconnecting)
        #expect(one.isStale)
        #expect(fleet.store.agents.count == 3)
        try fleet.laptop.publish([
            .put(id: "a1", Fleet.agent("one", .needsInput, substate: .question)),
            .delete(kind: EntityKind.agent, id: "a2"),
            .put(id: "a4", Fleet.agent("four", .ready)),
        ])
        // Nothing of this reached the store yet.
        #expect(one.record.state == .working)

        let update = try fleet.laptop.sync()
        #expect(update.cause == .resume)
        fleet.store.apply(DaemonBatch(status: fleet.laptop.status(.live), updates: [update]), from: .local)
        #expect(fleet.store.daemon(.local)?.link == .live)
        #expect(!one.isStale)
        #expect(fleet.store.agent(fleet.key("a1")) === one)
        #expect(one.record.state == .needsInput)
        #expect(fleet.store.agents.map(\.key.id).sorted() == ["a1", "a3", "a4"])
    }

    @Test("a daemon that starts again replaces its agents with the new snapshot")
    func newEpoch() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one")), .put(id: "a2", Fleet.agent("two"))])
        try fleet.laptopConnect()
        fleet.store.selection = fleet.key("a2")

        fleet.laptop.restart()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one again", .ready)), .put(id: "a9", Fleet.agent("nine"))])
        let update = try fleet.laptop.sync()
        #expect(update.cause == .snapshot)
        fleet.store.apply(DaemonBatch(status: fleet.laptop.status(.live), updates: [update]), from: .local)

        #expect(fleet.store.agents.map(\.key.id).sorted() == ["a1", "a9"])
        #expect(fleet.store.agent(fleet.key("a1"))?.title == "one again")
        // The selected agent is gone, so the selection is gone.
        #expect(fleet.store.selection == nil)
    }

    @Test("a daemon that disappears keeps its agents, and each of them shows as old")
    func daemonDisappears() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one", .needsInput))])
        try fleet.laptopConnect()
        let agent = try #require(fleet.store.agent(fleet.key("a1")))
        let daemon = try #require(fleet.store.daemon(.local))

        // No frame for 10 s: the link is stale. The last frame was 10 s before the status.
        fleet.store.apply(DaemonBatch(status: fleet.laptop.status(.stale, at: 70_000, silentMs: 10_000)), from: .local)
        #expect(daemon.link == .stale)
        #expect(agent.isStale)
        #expect(daemon.dataAsOfMs == FleetFixtures.nowMs - 10_000)
        #expect(AgentCardContent(agent).isStale)
        #expect(AgentCardContent(agent).asOfMs == FleetFixtures.nowMs - 10_000)

        // The link closes, and the socket then refuses the connection: no daemon.
        fleet.laptop.disconnect()
        fleet.store.tick(nowMs: FleetFixtures.nowMs + 30_000)
        fleet.store.apply(
            DaemonBatch(status: fleet.laptop.status(.backoff, at: 75_000, lastEnd: .connectFailed(refused: true))), from: .local)
        #expect(daemon.link == .noDaemon)
        // The time of the last live data does not move while the link is down.
        #expect(daemon.dataAsOfMs == FleetFixtures.nowMs - 10_000)
        #expect(fleet.store.agents.count == 1)
        #expect(agent.isStale)
        #expect(fleet.store.liveDaemonCount == 0)

        // The daemon is back.
        try fleet.laptopConnect()
        #expect(daemon.link == .live)
        #expect(daemon.dataAsOfMs == nil)
        #expect(!agent.isStale)
    }

    @Test("2 daemons with the same agent id give 2 agents")
    func sameAgentIDOnTwoDaemons() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([
            .put(id: "m-laptop", MachineRecord(host: "laptop.local")), .put(id: "a1", Fleet.agent("on the laptop", .working)),
        ])
        try fleet.worker.publish([
            .put(id: "m-worker", MachineRecord(host: "worker.local")), .put(id: "a1", Fleet.agent("on the worker", .failed)),
        ])
        try fleet.laptopConnect()
        try fleet.workerConnect()

        #expect(fleet.store.agents.count == 2)
        let local = try #require(fleet.store.agent(fleet.key("a1")))
        let remote = try #require(fleet.store.agent(fleet.key("a1", machine: "m-worker")))
        #expect(local !== remote)
        #expect(local.title == "on the laptop")
        #expect(remote.title == "on the worker")
        #expect(local.daemon.name == "laptop")
        #expect(remote.daemon.name == "worker")
        #expect(fleet.store.layout.devices.map(\.label) == ["laptop", "worker"])

        // A change on one daemon does not touch the agent of the other one.
        if let update = try fleet.worker.publish([.put(id: "a1", Fleet.agent("on the worker", .ready))]) {
            fleet.store.apply(DaemonBatch(updates: [update]), from: fleet.workerID)
        }
        #expect(remote.record.state == .ready)
        #expect(local.record.state == .working)

        // A removal on one daemon removes only its own agent.
        if let update = try fleet.worker.publish([.delete(kind: EntityKind.agent, id: "a1")]) {
            fleet.store.apply(DaemonBatch(updates: [update]), from: fleet.workerID)
        }
        #expect(fleet.store.agents.map(\.key) == [fleet.key("a1")])

        // A stale link makes only its own agents old.
        fleet.store.apply(DaemonBatch(status: fleet.worker.status(.stale, silentMs: 10_000)), from: fleet.workerID)
        #expect(!local.isStale)
    }

    @Test("a second link to the same machine adds no agent")
    func duplicateMachine() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one"))])
        try fleet.laptopConnect()
        // The second link reaches the same daemon by another address.
        var again = FixtureDaemon(machineID: "m-laptop")
        try again.publish([.put(id: "a1", Fleet.agent("one")), .put(id: "a2", Fleet.agent("two"))])
        let update = try again.sync()
        fleet.store.apply(DaemonBatch(status: again.status(.live), updates: [update]), from: fleet.workerID)

        #expect(fleet.store.daemon(fleet.workerID)?.duplicateOf == .local)
        #expect(fleet.store.agents.map(\.key) == [fleet.key("a1")])
    }

    @Test("a duplicate link becomes the primary link when the first link goes away (REL-04)")
    func duplicatePromoted() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one"))])
        try fleet.laptopConnect()
        var again = FixtureDaemon(machineID: "m-laptop")
        try again.publish([.put(id: "a1", Fleet.agent("one"))])
        fleet.store.apply(DaemonBatch(status: again.status(.live), updates: [try again.sync()]), from: fleet.workerID)
        // The duplicate follows its changes while the first link shows the machine.
        if let update = try again.publish([.put(id: "a2", Fleet.agent("two")), .delete(kind: EntityKind.agent, id: "a1")]) {
            fleet.store.apply(DaemonBatch(updates: [update]), from: fleet.workerID)
        }
        #expect(fleet.store.agents.map(\.key) == [fleet.key("a1")])

        fleet.store.removeDaemon(id: .local)
        let worker = try #require(fleet.store.daemon(fleet.workerID))
        #expect(worker.duplicateOf == nil)
        #expect(fleet.store.agents.map(\.key) == [fleet.key("a2")])
        #expect(fleet.store.layout.counts.total == 1)
        // The new primary link applies each next change.
        if let update = try again.publish([.put(id: "a3", Fleet.agent("three"))]) {
            fleet.store.apply(DaemonBatch(updates: [update]), from: fleet.workerID)
        }
        #expect(Set(fleet.store.agents.map(\.key)) == [fleet.key("a2"), fleet.key("a3")])
    }

    @Test("a duplicate link becomes the primary link when the first link reaches another machine")
    func duplicatePromotedOnMachineChange() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one"))])
        try fleet.laptopConnect()
        var again = FixtureDaemon(machineID: "m-laptop")
        try again.publish([.put(id: "b1", Fleet.agent("bee"))])
        fleet.store.apply(DaemonBatch(status: again.status(.live), updates: [try again.sync()]), from: fleet.workerID)
        #expect(fleet.store.daemon(fleet.workerID)?.duplicateOf == .local)

        // The first link now reaches another daemon, on another machine.
        var other = FixtureDaemon(machineID: "m-other")
        try other.publish([.put(id: "c1", Fleet.agent("sea"))])
        // The real link gives the whole replica after a new daemon (DaemonLink).
        fleet.store.apply(DaemonBatch(status: other.status(.live), content: other.store.allEntities), from: .local)

        #expect(fleet.store.daemon(fleet.workerID)?.duplicateOf == nil)
        #expect(fleet.store.daemon(.local)?.duplicateOf == nil)
        #expect(Set(fleet.store.agents.map(\.key)) == [fleet.key("b1"), fleet.key("c1", machine: "m-other")])
    }

    @Test("removing a link removes its agents")
    func removeDaemon() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one"))])
        try fleet.worker.publish([.put(id: "a1", Fleet.agent("other"))])
        try fleet.laptopConnect()
        try fleet.workerConnect()
        fleet.store.removeDaemon(id: fleet.workerID)
        #expect(fleet.store.daemons.map(\.id) == [.local])
        #expect(fleet.store.agents.map(\.key) == [fleet.key("a1")])
        #expect(fleet.store.layout.counts.total == 1)
        // A batch of a link that the store does not know changes nothing.
        fleet.store.apply(DaemonBatch(status: fleet.worker.status(.live)), from: fleet.workerID)
        #expect(fleet.store.daemons.count == 1)
    }

    @Test("an entity that does not decode is not shown and is counted")
    func undecodableEntity() throws {
        var fleet = Fleet()
        try fleet.laptopConnect()
        try fleet.laptopPublish([
            .put(id: "good", Fleet.agent("good")),
            // The state must be a string. A number is a wrong type.
            .put(EntityKey(kind: EntityKind.agent, id: "bad"), data: ["title": "bad", "state": 7]),
            .put(EntityKey(kind: EntityKind.worktree, id: "wt-bad"), data: ["repo_root": 12]),
            // A kind of a newer daemon.
            .put(EntityKey(kind: "budget", id: "b1"), data: ["limit": 5]),
        ])
        #expect(fleet.store.agents.map(\.key.id) == ["good"])
        #expect(fleet.store.daemon(.local)?.undecodableCount == 2)

        // An agent that was good and then does not decode is removed: the app does not show a value it cannot trust.
        try fleet.laptopPublish([.put(EntityKey(kind: EntityKind.agent, id: "good"), data: ["state": false])])
        #expect(fleet.store.agents.isEmpty)
    }

    @Test("an unknown state, substate or confidence of a newer daemon renders as Unknown")
    func unknownValues() throws {
        var fleet = Fleet()
        try fleet.laptopConnect()
        try fleet.laptopPublish([
            .put(
                EntityKey(kind: EntityKind.agent, id: "future"),
                data: [
                    "title": "telemetry-export", "harness": "codex-next", "state": "paused", "substate": "by_policy",
                    "confidence": "certain", "evidence": "", "capabilities": ["teleport"], "entrypoint": "watch",
                    "flags": ["seen": true, "muted": false], "new_field": ["nested": [1, 2, 3]],
                ]),
            .put(
                EntityKey(kind: EntityKind.agent, id: "half"),
                data: ["title": "half-known", "state": "working", "substate": "warp", "confidence": "high", "flags": [:]]),
        ])
        let future = try #require(fleet.store.agent(fleet.key("future")))
        #expect(future.record.state == .unrecognized("paused"))
        let content = AgentCardContent(future)
        #expect(content.stateLabel == "Unknown")
        // "Unknown, Unknown" says nothing more than "Unknown".
        #expect(content.substate == nil)
        #expect(!content.isSalient)
        #expect(StateStyle(future.record.state).symbol == "questionmark.circle.dashed")
        #expect(content.spoken(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone).contains("Unknown"))
        #expect(ConfidenceStyle.label(future.record.confidence) == "Unknown")
        // The agent has a place in the fleet: the section "Dormant", and the count "unknown".
        #expect(fleet.store.layout.dormant == [fleet.key("future")])
        #expect(fleet.store.layout.counts.unknown == 1)
        let fields = InspectorContent.fields(future, nowMs: FleetFixtures.nowMs, home: "/Users/dev")
        #expect(fields.first { $0.label == "Entrypoint" }?.value == "Unknown")
        #expect(fields.first { $0.label == "Can" }?.value == "1 unknown")

        let half = try #require(fleet.store.agent(fleet.key("half")))
        #expect(AgentCardContent(half).stateLabel == "Working")
        #expect(AgentCardContent(half).substate == "Unknown")
        #expect(fleet.store.layout.active == [fleet.key("half")])
    }

    @Test("the link state of the UI follows the link status")
    func linkStates() {
        func state(_ link: LinkState, wasLive: Bool, lastEnd: LinkEndReason? = nil) -> FleetLinkState {
            FleetLinkState(status: LinkStatus(state: link, since: .zero, lastEnd: lastEnd), wasLive: wasLive)
        }
        #expect(state(.connecting, wasLive: false) == .connecting)
        #expect(state(.handshaking, wasLive: false) == .connecting)
        #expect(state(.syncing, wasLive: false) == .connecting)
        #expect(state(.live, wasLive: true) == .live)
        #expect(state(.stale, wasLive: true) == .stale)
        #expect(state(.connecting, wasLive: true) == .reconnecting)
        #expect(state(.syncing, wasLive: true) == .reconnecting)
        #expect(state(.backoff, wasLive: true, lastEnd: .heartbeatTimeout) == .reconnecting)
        #expect(state(.backoff, wasLive: false, lastEnd: .connectFailed(refused: true)) == .noDaemon)
        #expect(state(.connecting, wasLive: true, lastEnd: .connectFailed(refused: true)) == .noDaemon)
        #expect(state(.disabled, wasLive: false) == .noDaemon)
        for value in FleetLinkState.allCases {
            #expect(!value.label.isEmpty)
            #expect(value.isLive == (value == .live))
        }
    }

    @Test("the first status of a link that finds no daemon gives no time of the last data")
    func neverLive() {
        let fleet = Fleet()
        fleet.store.apply(
            DaemonBatch(status: fleet.laptop.status(.backoff, lastEnd: .connectFailed(refused: true))), from: .local)
        let daemon = fleet.store.daemon(.local)
        #expect(daemon?.link == .noDaemon)
        #expect(daemon?.dataAsOfMs == nil)
        #expect(daemon?.name == "This Mac")
    }

    @Test("batches merge in order")
    func batchMerge() throws {
        var daemon = FixtureDaemon(machineID: "m-laptop")
        let first = try daemon.sync()
        let second = try #require(try daemon.publish([.put(id: "a1", Fleet.agent("one"))]))
        var batch = DaemonBatch()
        #expect(batch.isEmpty)
        batch.merge(DaemonBatch(status: daemon.status(.syncing), updates: [first]))
        batch.merge(DaemonBatch(updates: [second]))
        batch.merge(DaemonBatch(status: daemon.status(.live)))
        #expect(batch.status?.state == .live)
        #expect(batch.updates == [first, second])
    }

    @Test("the hook state of the machine gives the limit of the state detection")
    func limitedDetection() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "m-laptop", MachineRecord(host: "laptop.local", hooks: .missing))])
        try fleet.laptopConnect()
        let daemon = try #require(fleet.store.daemon(.local))
        #expect(daemon.hasLimitedDetection)
        try fleet.laptopPublish([.put(id: "m-laptop", MachineRecord(host: "laptop.local", hooks: .partial))])
        #expect(daemon.hasLimitedDetection)
        try fleet.laptopPublish([.put(id: "m-laptop", MachineRecord(host: "laptop.local", hooks: .installed))])
        #expect(!daemon.hasLimitedDetection)
        // A hook state of a newer daemon is not a known limit.
        try fleet.laptopPublish([.put(id: "m-laptop", MachineRecord(host: "laptop.local", hooks: .unrecognized("managed")))])
        #expect(!daemon.hasLimitedDetection)
    }

    @Test("the selection moves with the arrow keys and stops at each end")
    func selection() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([
            .put(id: "n1", Fleet.agent("n1", .needsInput, ageSeconds: 300)), .put(id: "n2", Fleet.agent("n2", .needsInput, ageSeconds: 200)),
            .put(id: "w1", Fleet.agent("w1", .working, ageSeconds: 100)), .put(id: "i1", Fleet.agent("i1", .idle, substate: .recent)),
        ])
        try fleet.laptopConnect()
        let store = fleet.store
        store.gridColumns = 2
        #expect(store.navigableKeys.map(\.id) == ["n1", "n2", "w1"])
        store.move(.down)
        #expect(store.selection?.id == "n1")
        store.move(.right)
        #expect(store.selection?.id == "n2")
        store.move(.down)
        #expect(store.selection?.id == "w1")
        store.move(.down)
        #expect(store.selection?.id == "w1")
        // The section "Idle Today" is collapsed, so the arrow keys do not go into it.
        store.isIdleExpanded = true
        store.move(.down)
        #expect(store.selection?.id == "i1")
        store.move(.up)
        store.move(.up)
        #expect(store.selection?.id == "n1")
        store.move(.up)
        #expect(store.selection?.id == "n1")

        store.isInspectorPresented = false
        store.selection = nil
        store.openInspector()
        #expect(store.selection?.id == "n1")
        #expect(store.isInspectorPresented)
    }
}

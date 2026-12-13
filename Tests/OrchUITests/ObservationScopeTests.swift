// The observation scope of the fleet: a change of one agent invalidates the card of that agent only.
// `withObservationTracking` is the mechanism that SwiftUI uses to decide which view body to run again.
// One tracking scope in these tests stands for one view body.
import Foundation
import Observation
import OrchCore
import Synchronization
import Testing

@testable import OrchUI

/// Counts how many times a scope became invalid.
private final class Invalidations: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
}

/// Starts one scope. The scope becomes invalid one time at most, as a view body does until it runs again.
@MainActor
private func track(_ read: () -> Void) -> Invalidations {
    let counter = Invalidations()
    withObservationTracking(read) { counter.add() }
    return counter
}

/// The scope of a card: the card reads its agent only through `AgentCardContent`.
@MainActor
private func trackCard(_ agent: AgentModel) -> Invalidations {
    track { _ = AgentCardContent(agent) }
}

/// The scopes of the views that read the whole fleet: the grid, the count strip, the sidebar, the list of links.
@MainActor
private func trackFleet(_ store: FleetStore) -> Invalidations {
    track {
        _ = store.layout
        _ = store.agents.count
        _ = store.daemons.count
    }
}

@MainActor
@Suite("Observation scope")
struct ObservationScopeTests {
    /// A fleet of 2 devices with 2 agents on the laptop and 1 on the worker, each link live.
    private func fleet() throws -> Fleet {
        var fleet = Fleet()
        try fleet.laptop.publish([
            .put(id: "a1", Fleet.agent("one", activity: "Reading Package.swift")),
            .put(id: "a2", Fleet.agent("two", activity: "Running the tests")),
        ])
        try fleet.worker.publish([.put(id: "w1", Fleet.agent("three"))])
        try fleet.laptopConnect()
        try fleet.workerConnect()
        return fleet
    }

    @Test("a new activity line of one agent invalidates the card of that agent only")
    func activityChange() throws {
        var fleet = try fleet()
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        let two = try #require(fleet.store.agent(fleet.key("a2")))
        let three = try #require(fleet.store.agent(fleet.key("w1", machine: "m-worker")))
        let cardOne = trackCard(one)
        let cardTwo = trackCard(two)
        let cardThree = trackCard(three)
        let whole = trackFleet(fleet.store)
        let device = track { _ = one.daemon.name; _ = one.daemon.link }

        try fleet.laptopPublish([.put(id: "a1", Fleet.agent("one", activity: "Editing Sources/App.swift"))])

        #expect(cardOne.value == 1)
        #expect(cardTwo.value == 0)
        #expect(cardThree.value == 0)
        #expect(whole.value == 0)
        #expect(device.value == 0)
    }

    @Test("a burst of 500 changes of one agent never invalidates another card")
    func burst() throws {
        var fleet = try fleet()
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        let two = try #require(fleet.store.agent(fleet.key("a2")))
        let cardTwo = trackCard(two)
        let whole = trackFleet(fleet.store)
        var cardOneRuns = 0
        for step in 0..<500 {
            // The card of agent 1 runs again after each change, as SwiftUI does.
            let cardOne = trackCard(one)
            try fleet.laptopPublish([.put(id: "a1", Fleet.agent("one", activity: "Step \(step)"))])
            cardOneRuns += cardOne.value
        }
        #expect(cardOneRuns == 500)
        #expect(cardTwo.value == 0)
        #expect(whole.value == 0)
    }

    @Test("a record that does not change invalidates nothing")
    func sameRecord() throws {
        var fleet = try fleet()
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        let cardOne = trackCard(one)
        let whole = trackFleet(fleet.store)
        // The daemon sends the entity again with the same data. The store keeps the record.
        try fleet.laptopPublish([.put(id: "a1", Fleet.agent("one", activity: "Reading Package.swift"))])
        #expect(cardOne.value == 0)
        #expect(whole.value == 0)
    }

    @Test("a state change that moves an agent to another section invalidates the layout, and no other card")
    func sectionChange() throws {
        var fleet = try fleet()
        let two = try #require(fleet.store.agent(fleet.key("a2")))
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        let cardOne = trackCard(one)
        let cardTwo = trackCard(two)
        let layout = track { _ = fleet.store.layout }
        let list = track { _ = fleet.store.agents.count }

        try fleet.laptopPublish([.put(id: "a1", Fleet.agent("one", .needsInput, substate: .permission))])

        #expect(cardOne.value == 1)
        #expect(cardTwo.value == 0)
        #expect(layout.value == 1)
        // The set of agents did not change.
        #expect(list.value == 0)
        #expect(fleet.store.layout.needsAttention == [fleet.key("a1")])
    }

    @Test("a new agent invalidates the fleet scopes and no card")
    func newAgent() throws {
        var fleet = try fleet()
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        let cardOne = trackCard(one)
        let list = track { _ = fleet.store.agents.count }
        try fleet.laptopPublish([.put(id: "a9", Fleet.agent("nine"))])
        #expect(list.value == 1)
        #expect(cardOne.value == 0)
    }

    @Test("a stale link invalidates the cards of its device only, and the layout one time for the counts")
    func staleLink() throws {
        let fleet = try fleet()
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        let three = try #require(fleet.store.agent(fleet.key("w1", machine: "m-worker")))
        let cardOne = trackCard(one)
        let cardThree = trackCard(three)
        let layout = track { _ = fleet.store.layout }

        fleet.store.apply(DaemonBatch(status: fleet.laptop.status(.stale, at: 70_000, silentMs: 10_000)), from: .local)

        #expect(cardOne.value == 1)
        #expect(cardThree.value == 0)
        // The working agents of the stale device leave the Working count, so the layout changes one time.
        #expect(layout.value == 1)
        #expect(fleet.store.layout.counts.working == 1)
        #expect(fleet.store.layout.counts.staleWorking == 2)
        #expect(AgentCardContent(one).isStale)
        #expect(!AgentCardContent(three).isStale)
    }

    @Test("a clock tick invalidates the age texts, and the layout only when the minute changes")
    func clockTick() throws {
        let fleet = try fleet()
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        let cardOne = trackCard(one)
        let age = track { _ = fleet.store.clock.nowMs }
        let layout = track { _ = fleet.store.layout }

        // The fixture time is at the start of a minute, so 1 s later is the same minute.
        fleet.store.tick(nowMs: FleetFixtures.nowMs + 1_000)
        #expect(age.value == 1)
        #expect(cardOne.value == 0)
        #expect(layout.value == 0)

        // A new minute builds the layout again. No agent moved, so the layout is equal and stays.
        let layoutLater = track { _ = fleet.store.layout }
        fleet.store.tick(nowMs: FleetFixtures.nowMs + 61_000)
        #expect(layoutLater.value == 0)
        #expect(cardOne.value == 0)
    }

    @Test("a new selection does not invalidate a card")
    func selection() throws {
        let fleet = try fleet()
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        let cardOne = trackCard(one)
        let layout = track { _ = fleet.store.layout }
        fleet.store.selection = one.key
        #expect(cardOne.value == 0)
        #expect(layout.value == 0)
    }

    @Test("a selection move invalidates the selection flag of the old and the new agent only")
    func selectionFlag() throws {
        let fleet = try fleet()
        let one = try #require(fleet.store.agent(fleet.key("a1")))
        let two = try #require(fleet.store.agent(fleet.key("a2")))
        let three = try #require(fleet.store.agent(fleet.key("w1", machine: "m-worker")))
        fleet.store.selection = one.key
        #expect(one.isSelected)
        let flagOne = track { _ = one.isSelected }
        let flagTwo = track { _ = two.isSelected }
        let flagThree = track { _ = three.isSelected }
        fleet.store.selection = two.key
        #expect(!one.isSelected)
        #expect(two.isSelected)
        #expect(flagOne.value == 1)
        #expect(flagTwo.value == 1)
        #expect(flagThree.value == 0)
        fleet.store.selection = nil
        #expect(!two.isSelected)
    }

    @Test("a new filter text invalidates the text and no other part of the filter")
    func filterParts() throws {
        let fleet = try fleet()
        let store = fleet.store
        let scope = track { _ = store.scope }
        let state = track { _ = store.stateFilter }
        let harness = track { _ = store.harnessFilter }
        let narrowed = track { _ = store.isNarrowed }
        let text = track { _ = store.filterText }
        store.filterText = "a"
        #expect(text.value == 1)
        #expect(narrowed.value == 1)
        let narrowedAgain = track { _ = store.isNarrowed }
        store.filterText = "ab"
        #expect(narrowedAgain.value == 0)
        #expect(scope.value == 0); #expect(state.value == 0); #expect(harness.value == 0)
        #expect(store.filter.text == "ab")
        #expect(store.isNarrowed == store.filter.isNarrowed)
    }
}

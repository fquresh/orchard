// Tests of the stress fixture: size, unique ids, a repeatable fleet, and the update rate.
import OrchCore
import Testing

@testable import OrchUIPrototype

@Suite struct StressFixtureTests {
    static let nowMs: Int64 = 1_772_469_120_000

    @Test func makesTheRequestedCountWithUniqueIDs() {
        let fleet = StressFleet.make(count: 200, updatesPerAgentPerSecond: 10, ticksPerSecond: 100, movesPerSecond: 2, nowMs: Self.nowMs)
        #expect(fleet.agents.count == 200)
        #expect(Set(fleet.agents.map(\.id)).count == 200)
        #expect(fleet.perTick == 20)
        #expect(fleet.moveEvery == 50)
    }

    @Test func theSameSeedGivesTheSameFleet() {
        let a = StressFleet.make(count: 50, updatesPerAgentPerSecond: 1, ticksPerSecond: 10, movesPerSecond: 0, nowMs: Self.nowMs)
        let b = StressFleet.make(count: 50, updatesPerAgentPerSecond: 1, ticksPerSecond: 10, movesPerSecond: 0, nowMs: Self.nowMs)
        #expect(a.agents == b.agents)
    }

    @Test func theMixHasAttentionWorkAndAnIdleMajority() {
        let fleet = StressFleet.make(count: 200, updatesPerAgentPerSecond: 10, ticksPerSecond: 100, movesPerSecond: 2, nowMs: Self.nowMs)
        let states = fleet.agents.map(\.record.state)
        #expect(states.filter { $0 == .needsInput }.count >= 4)
        #expect(states.filter { $0 == .working }.count >= 30)
        #expect(states.filter { $0 == .idle || $0 == .ended }.count >= 100)
    }

    @Test func oneSecondOfTicksChangesEachAgentAtTheRate() {
        var fleet = StressFleet.make(count: 200, updatesPerAgentPerSecond: 10, ticksPerSecond: 100, movesPerSecond: 0, nowMs: Self.nowMs)
        var puts = 0
        for tick in 1...100 { puts += fleet.updates(tick: tick, nowMs: Self.nowMs + Int64(tick) * 10).count }
        #expect(puts == 2_000)
    }
}

@Suite struct StressFixtureLiveOnlyTests {
    @Test func liveOnlyChangesOnlyLiveAgents() {
        var fleet = StressFleet.make(
            count: 200, updatesPerAgentPerSecond: 10, ticksPerSecond: 100, movesPerSecond: 0, liveOnly: true,
            nowMs: StressFixtureTests.nowMs)
        let live = Set(fleet.agents.filter { StressFleet.isLive($0.record.state) }.map(\.id))
        var changed = Set<String>()
        var puts = 0
        for tick in 1...100 {
            for change in fleet.updates(tick: tick, nowMs: StressFixtureTests.nowMs) {
                if case .put(let key, _) = change { changed.insert(key.id) }
                puts += 1
            }
        }
        #expect(changed == live)
        #expect(abs(puts - live.count * 10) <= 100)
    }
}

import OrchCore
import Testing
@testable import OrchUI

@MainActor
struct OrchardTests {
    @Test func unknownCounterRevealsItsRows() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([
            .put(id: "1", Fleet.agent("unknown", .unknown)),
            .put(id: "2", Fleet.agent("future", .unrecognized("paused"))),
            .put(id: "3", Fleet.agent("other", .working)),
        ])
        try fleet.laptopConnect()
        #expect(fleet.store.counts.unknown == 2)
        fleet.store.toggleStateFilter(.unknown)
        #expect(fleet.store.isDormantExpanded)
        #expect(fleet.store.layout.dormant.count == 2)
        #expect(fleet.store.visibleCount == 2)
        fleet.store.toggleStateFilter(.unknown)
        #expect(fleet.store.visibleCount == 3)
    }

    @Test func completeFleetEvenWhenFiltered() throws {
        var fleet = Fleet()
        var agent = Fleet.agent("private-task", .working, worktree: "tree")
        agent.progress = AgentProgress(context: .init(tokens: 90, limit: 100))
        try fleet.laptop.publish([
            .put(id: "1", agent),
            .put(id: "tree", WorktreeRecord(repoRoot: "/private/project", branch: "feature/test")),
        ])
        try fleet.worker.publish([.put(id: "1", Fleet.agent("private-history", .ended))])
        try fleet.laptopConnect()
        try fleet.workerConnect()
        fleet.store.toggleStateFilter(.working)
        let card = try #require(fleet.store.agent(fleet.key("1"))?.card)
        #expect(card.context == "ctx 90%")
        #expect(card.contextUsage?.fraction == 0.9)
        #expect(card.placeText.contains("feature/test"))
        let report = fleet.store.fleetReport(includeNames: false)
        let devices = try #require(report["devices"]?.arrayValue)
        #expect(devices.count == 2)
        #expect(devices.last?["snapshot"]?["dormant"] == 1)
        let text = String(decoding: report.encoded(), as: UTF8.self)
        #expect(!text.contains("private"))
        #expect(!text.contains("feature/test"))
        let named = fleet.store.fleetReport(includeNames: true)
        #expect(named["devices"]?.arrayValue?.first?["snapshot"]?["agents"]?.arrayValue?.first?["branch"] == "feature/test")
        fleet.store.apply(DaemonBatch(status: fleet.worker.status(.stale, silentMs: 10_000)), from: fleet.workerID)
        let stale = fleet.store.fleetReport(includeNames: true)["devices"]?.arrayValue?.last
        #expect(stale?["live"] == false)
        #expect(stale?["snapshot"] == nil)
        #expect(stale?["last_known"]?["dormant"] == 1)
    }
}

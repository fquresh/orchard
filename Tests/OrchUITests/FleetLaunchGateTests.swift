// The launch gate: the work that waits for the first fleet frame runs once, in order, and later work runs at once.
import Foundation
import OrchCore
import Testing

@testable import OrchUI

@MainActor
@Suite("FleetLaunchGate")
struct FleetLaunchGateTests {
    @Test("work waits until the gate opens, runs once in order, and work after the opening runs at once")
    func order() {
        let gate = FleetLaunchGate()
        gate.isSettled = { false }
        var log: [String] = []
        gate.afterFirstFleetFrame { log.append("menu bar") }
        gate.afterFirstFleetFrame { log.append("inspector") }
        #expect(log.isEmpty)
        gate.open()
        gate.open()
        #expect(log == ["menu bar", "inspector"])
        gate.afterFirstFleetFrame { log.append("late") }
        #expect(log == ["menu bar", "inspector", "late"])
    }

    @Test("a store settles with agents, or with a link that says no daemon, not with an empty connecting link")
    func settled() throws {
        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs))
        store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
        #expect(!store.launch.isSettled())
        let daemon = try #require(store.daemon(.local))
        daemon.link = .noDaemon
        #expect(store.launch.isSettled())
        daemon.link = .live
        // Live with no machine record yet: the replica is still on its way.
        #expect(!store.launch.isSettled())
    }

    @Test("with no daemon on the socket, the wait for the first replica ends early and the store says so")
    func waitNoDaemon() throws {
        let name = "orch-gate-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let suite = "orch-ui-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = FleetSession(environment: ["ORCHARD_SOCKET": directory + "/none.sock"], home: "/home/tester", defaults: defaults)
        session.startLink()
        defer { session.stop() }
        // A bound far above the refused dial, so a slow test machine still settles.
        #expect(session.waitForFirstReplica(limit: 10))
        #expect(session.store.daemon(.local)?.link == .noDaemon)
    }
}

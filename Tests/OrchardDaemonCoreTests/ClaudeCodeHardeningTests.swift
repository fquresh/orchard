import OrchCore
import OrchardDaemonCore
import Testing

// Review findings REL-01 and REL-06: a damaged session file must not trap, and a cut list must show in the health.

@Suite("ClaudeCode adapter with damaged input")
struct ClaudeCodeHardeningTests {
    @Test("a session file with far times gives an agent, and the reducer does not trap")
    func farTimesInSessionFile() {
        let fixture = ClaudeFixture()
        let members: [String: JSONValue] = [
            "pid": .int(4242), "sessionId": .string("0a1b2c3d-1111-4222-8333-444455556666"), "cwd": .string("/home/dev/api-tests"),
            "startedAt": .int(.min), "updatedAt": .int(.max), "statusUpdatedAt": .int(.max), "status": .string("idle"),
            "procStart": .string("Mon Jan 1 00:00:00 99999"), "kind": .string("interactive"), "entrypoint": .string("cli"),
        ]
        fixture.dir.write("sessions/4242.json", bytes: JSONValue.object(members).encoded())
        fixture.processes.set(pid: 4242, startMs: fixture.clock.wallMs() - 3_600_000)
        let adapter = fixture.adapter()
        let report = adapter.refresh()
        var reducer = AgentReducer()
        let output = reducer.reduce(report.observations, now: fixture.clock.now(), wallMs: fixture.clock.wallMs())
        #expect(output.agents.count == report.observations.count)
        for agent in output.agents.values {
            // The far times are dropped. The fallback is the stamp of the file, which is a real time.
            #expect(agent.sinceMs.map { (1_000_000_000_000...4_102_444_800_000).contains($0) } ?? true)
        }
    }

    @Test("session files over the limit show in the health")
    func sessionLimit() {
        let fixture = ClaudeFixture()
        fixture.options.maxSessions = 2
        for pid in Int32(101)...103 { fixture.session(pid: pid, id: "0a1b2c3d-1111-4222-8333-44445555\(pid)0", status: "busy") }
        let report = fixture.adapter().refresh()
        #expect(report.observations.count == 2)
        #expect(report.health.health == .degraded)
        #expect(report.health.detail?.contains("1 session files over the limit of 2 are not shown") == true)
    }

    @Test("a sessions folder with more entries than the listing limit shows in the health")
    func listingLimit() {
        let fixture = ClaudeFixture()
        fixture.options.maxSessions = 1
        fixture.session(pid: 101, id: "0a1b2c3d-1111-4222-8333-444455551010", status: "busy")
        for index in 0..<5 { fixture.dir.write("sessions/other-\(index).tmp", "x") }
        let report = fixture.adapter().refresh()
        #expect(report.health.health == .degraded)
        #expect(report.health.detail?.contains("has more than 4 entries") == true)
    }
}

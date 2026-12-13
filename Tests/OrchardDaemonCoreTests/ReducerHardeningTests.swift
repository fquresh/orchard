import OrchCore
import OrchardDaemonCore
import Testing

// Review findings REL-01, REL-07 and REL-09: far times and duplicate ids must not trap or vanish in silence.

private let t0 = Instant(milliseconds: 5_000_000)
private let wall0: Int64 = 1_796_904_000_000

private func observation(
    entityID: String = "cc:s1", session: String = "s1", pid: Int32 = 100, claim: StateClaim, facts: AgentFacts
) -> AgentObservation {
    var facts = facts
    facts.pid = pid
    return AgentObservation(
        ref: AgentRef(adapter: "claude-code", nativeID: session, sessionID: session, pids: [pid], cwd: "/home/dev/api-tests"),
        entityID: entityID, identity: .firstParty, facts: facts, claim: claim)
}

private func ready(sinceMs: Int64?) -> StateClaim {
    StateClaim(
        state: .ready, substate: .turnEnded, confidence: .high, evidence: "session file: status idle", tier: .firstParty,
        sinceMs: sinceMs)
}

@Suite("AgentReducer with damaged input")
struct ReducerHardeningTests {
    static let farTimes: [Int64] = [.max, .min, -1, 0, 4_102_444_800_001]

    @Test("a far time in a claim or in the facts is dropped and counted, and nothing traps", arguments: farTimes)
    func farTimeInObservation(_ far: Int64) {
        var reducer = AgentReducer()
        let facts = AgentFacts(
            title: "api-tests", harness: "claude-code", turnStartedMs: far, turnEndedMs: far, lastEventMs: far)
        let output = reducer.reduce([observation(claim: ready(sinceMs: far), facts: facts)], now: t0, wallMs: wall0)
        let agent = output.agents["cc:s1"]
        #expect(agent?.state == .ready)
        #expect(output.droppedTimes == 4)
        // With no plausible time, `since` is the wall time of the reducer.
        #expect(agent?.sinceMs == wall0)
        // The dormant rule needs a turn end, so no wake time comes from a dropped time.
        #expect(output.wakeAt == nil)
    }

    @Test("a far wall time of the daemon clock does not trap", arguments: [Int64.max, Int64.min, 0])
    func farWallTime(_ wall: Int64) {
        var reducer = AgentReducer()
        let facts = AgentFacts(title: "api-tests", harness: "claude-code", turnEndedMs: wall0 - 60_000)
        let output = reducer.reduce(
            [observation(claim: ready(sinceMs: wall0 - 60_000), facts: facts)], now: Instant(milliseconds: wall), wallMs: wall)
        #expect(output.agents["cc:s1"]?.state != nil)
        reducer.markSeen(agentID: "cc:s1", atMs: wall)
        _ = reducer.reduce(
            [observation(claim: ready(sinceMs: wall0 - 60_000), facts: facts)], now: Instant(milliseconds: wall), wallMs: wall)
    }

    @Test("a far seen time is ignored")
    func farSeenTime() {
        var reducer = AgentReducer()
        let facts = AgentFacts(title: "api-tests", harness: "claude-code", turnEndedMs: wall0 - 60_000)
        let claim = ready(sinceMs: wall0 - 60_000)
        reducer.markSeen(agentID: "cc:s1", atMs: .max)
        let output = reducer.reduce([observation(claim: claim, facts: facts)], now: t0, wallMs: wall0)
        #expect(output.agents["cc:s1"]?.state == .ready)
        #expect(output.agents["cc:s1"]?.flags.seen == false)
    }

    @Test("two groups with one id keep the first and report the conflict")
    func idConflict() {
        var reducer = AgentReducer()
        let facts = AgentFacts(title: "api-tests", harness: "claude-code")
        let working = StateClaim(
            state: .working, confidence: .high, evidence: "session file: status busy", tier: .firstParty, sinceMs: wall0)
        let output = reducer.reduce(
            [
                observation(session: "s1", pid: 100, claim: working, facts: facts),
                observation(session: "s2", pid: 200, claim: ready(sinceMs: wall0), facts: facts),
            ], now: t0, wallMs: wall0)
        #expect(output.agents.count == 1)
        #expect(output.conflicts == ["cc:s1"])
        #expect(output.droppedTimes == 0)
    }

    @Test("normal input reports no conflict and no dropped time")
    func cleanInput() {
        var reducer = AgentReducer()
        let facts = AgentFacts(title: "api-tests", harness: "claude-code", turnEndedMs: wall0 - 1_000)
        let output = reducer.reduce([observation(claim: ready(sinceMs: wall0 - 1_000), facts: facts)], now: t0, wallMs: wall0)
        #expect(output.conflicts.isEmpty)
        #expect(output.droppedTimes == 0)
        #expect(output.agents["cc:s1"]?.sinceMs == wall0 - 1_000)
    }
}

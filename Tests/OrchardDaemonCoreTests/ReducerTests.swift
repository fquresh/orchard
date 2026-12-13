import OrchCore
import OrchardDaemonCore
import Testing

// Builders of observations with invented values.

/// A claim as the ClaudeCode adapter gives it from a first-party status.
private func firstParty(
    _ state: AgentState, _ substate: AgentSubstate? = nil, confidence: Confidence = .high, evidence: String = "session file: status",
    sinceMs: Int64? = nil
) -> StateClaim {
    StateClaim(state: state, substate: substate, confidence: confidence, evidence: evidence, tier: .firstParty, sinceMs: sinceMs)
}

/// A claim as the Herdr adapter gives it.
private func herdr(
    _ state: AgentState, _ substate: AgentSubstate? = nil, confidence: Confidence = .medium, evidence: String = "herdr: agent_status"
) -> StateClaim {
    StateClaim(state: state, substate: substate, confidence: confidence, evidence: evidence, tier: .multiplexer)
}

private func claudeObservation(
    session: String = "s1", pid: Int32 = 100, cwd: String? = "/home/dev/api-tests", claim: StateClaim,
    facts: AgentFacts = AgentFacts(title: "api-tests", harness: "claude-code", capabilities: [.timeline, .tokens])
) -> AgentObservation {
    var facts = facts
    facts.pid = pid
    facts.cwd = cwd
    return AgentObservation(
        ref: AgentRef(adapter: "claude-code", nativeID: session, sessionID: session, pids: [pid], cwd: cwd, agent: "claude"),
        entityID: "cc:" + session, identity: .firstParty, facts: facts, claim: claim)
}

private func herdrObservation(
    pane: String = "w1:p1", session: String? = nil, pids: [Int32] = [], pidsKnown: Bool = true,
    cwd: String? = "/home/dev/api-tests", agent: String? = "claude", claim: StateClaim
) -> AgentObservation {
    AgentObservation(
        ref: AgentRef(
            adapter: "herdr", nativeID: "main/" + pane, sessionID: session, pids: pids, pidsKnown: pidsKnown,
            pane: PaneKey(session: "main", pane: pane), cwd: cwd, agent: agent),
        entityID: "herdr:main/" + pane, identity: .derived,
        facts: AgentFacts(
            title: "claude - api-tests", harness: "claude-code", cwd: cwd,
            locator: AgentLocator(session: "main", workspace: "w1", tab: "w1:t1", pane: pane)),
        claim: claim)
}

private let t0 = Instant(milliseconds: 5_000_000)
private let wall0: Int64 = 1_796_904_000_000

@Suite("AgentReducer")
struct ReducerTests {
    // MARK: - The table of source combinations

    struct Row: Sendable, CustomTestStringConvertible {
        var name: String
        var claude: StateClaim?
        var herdr: StateClaim?
        var state: AgentState
        var substate: AgentSubstate?
        var confidence: Confidence
        var evidence: String

        var testDescription: String { name }
    }

    static let rows: [Row] = [
        Row(
            name: "status busy alone", claude: firstParty(.working, .thinking, evidence: "session file: status busy"), herdr: nil,
            state: .working, substate: .thinking, confidence: .high, evidence: "session file: status busy"),
        Row(
            name: "status busy wins against a herdr fallback", claude: firstParty(.working, evidence: "session file: status busy"),
            herdr: herdr(.unknown, confidence: .low, evidence: "herdr: agent_status idle is the fallback of herdr"),
            state: .working, substate: nil, confidence: .high, evidence: "session file: status busy"),
        Row(
            name: "status busy wins against herdr blocked",
            claude: firstParty(.working, evidence: "session file: status busy"),
            herdr: herdr(.needsInput, .question, evidence: "herdr: agent_status blocked"),
            state: .working, substate: nil, confidence: .high, evidence: "session file: status busy"),
        Row(
            name: "a permission prompt wins against herdr working",
            claude: firstParty(.needsInput, .permission, evidence: "session file: status waiting, permission prompt"),
            herdr: herdr(.working, evidence: "herdr: agent_status working"),
            state: .needsInput, substate: .permission, confidence: .high,
            evidence: "session file: status waiting, permission prompt"),
        Row(
            name: "no first-party status, herdr working",
            claude: .unknown("session file: no status field", tier: .firstParty),
            herdr: herdr(.working, evidence: "herdr: agent_status working"),
            state: .working, substate: nil, confidence: .medium, evidence: "herdr: agent_status working"),
        Row(
            name: "no first-party status, herdr blocked",
            claude: .unknown("session file: no status field", tier: .firstParty),
            herdr: herdr(.needsInput, .question, evidence: "herdr: agent_status blocked"),
            state: .needsInput, substate: .question, confidence: .medium, evidence: "herdr: agent_status blocked"),
        Row(
            name: "no first-party status, herdr done",
            claude: .unknown("session file: no status field", tier: .firstParty),
            herdr: herdr(.ready, confidence: .low, evidence: "herdr: agent_status done"),
            state: .ready, substate: nil, confidence: .low, evidence: "herdr: agent_status done"),
        Row(
            name: "no first-party status, a raw idle of herdr",
            claude: .unknown("session file: no status field", tier: .firstParty),
            herdr: herdr(.idle, confidence: .low, evidence: "herdr: agent_status idle"),
            state: .unknown, substate: nil, confidence: .low, evidence: "session file: no status field"),
        Row(
            name: "herdr alone, a raw idle", claude: nil, herdr: herdr(.idle, confidence: .low, evidence: "herdr: agent_status idle"),
            state: .unknown, substate: nil, confidence: .low,
            evidence: "herdr: agent_status idle; this source cannot prove idle"),
        Row(
            name: "herdr alone, a raw idle with a high confidence", claude: nil,
            herdr: herdr(.idle, .recent, confidence: .high, evidence: "herdr: agent_status idle"),
            state: .unknown, substate: nil, confidence: .low,
            evidence: "herdr: agent_status idle; this source cannot prove idle"),
        Row(
            name: "herdr alone, working", claude: nil, herdr: herdr(.working, evidence: "herdr: agent_status working"),
            state: .working, substate: nil, confidence: .medium, evidence: "herdr: agent_status working"),
        Row(
            name: "herdr alone, blocked", claude: nil, herdr: herdr(.needsInput, .question, evidence: "herdr: agent_status blocked"),
            state: .needsInput, substate: .question, confidence: .medium, evidence: "herdr: agent_status blocked"),
        Row(
            name: "herdr alone, unknown", claude: nil, herdr: .unknown("herdr: agent_status unknown", tier: .multiplexer),
            state: .unknown, substate: nil, confidence: .low, evidence: "herdr: agent_status unknown"),
        Row(
            name: "a dead process wins against herdr working",
            claude: firstParty(.ended, .exited, evidence: "process 100 is gone"),
            herdr: herdr(.working, evidence: "herdr: agent_status working"),
            state: .ended, substate: .exited, confidence: .high, evidence: "process 100 is gone"),
        Row(
            name: "a turn end 1 h ago is ready",
            claude: firstParty(.ready, .turnEnded, evidence: "session file: status idle", sinceMs: wall0 - 3_600_000), herdr: nil,
            state: .ready, substate: .turnEnded, confidence: .high, evidence: "session file: status idle"),
        Row(
            name: "a turn end 25 h ago is idle dormant",
            claude: firstParty(.ready, .turnEnded, evidence: "session file: status idle", sinceMs: wall0 - 25 * 3_600_000),
            herdr: nil, state: .idle, substate: .dormant, confidence: .high,
            evidence: "session file: status idle; the turn ended 24 h ago or more"),
        Row(
            name: "a weak transcript guess gives way to herdr blocked",
            claude: StateClaim(
                state: .working, substate: .tool, confidence: .low, evidence: "transcript: a tool call is open", tier: .transcript),
            herdr: herdr(.needsInput, .question, evidence: "herdr: agent_status blocked"),
            state: .needsInput, substate: .question, confidence: .medium, evidence: "herdr: agent_status blocked"),
        Row(
            name: "a medium transcript state wins against herdr working",
            claude: StateClaim(
                state: .needsInput, substate: .question, confidence: .medium, evidence: "transcript: AskUserQuestion is open",
                tier: .transcript),
            herdr: herdr(.working, evidence: "herdr: agent_status working"),
            state: .needsInput, substate: .question, confidence: .medium, evidence: "transcript: AskUserQuestion is open"),
        Row(
            name: "two weak claims: the better source wins",
            claude: StateClaim(
                state: .working, substate: .tool, confidence: .low, evidence: "transcript: a tool call is open", tier: .transcript),
            herdr: herdr(.ready, confidence: .low, evidence: "herdr: agent_status done"),
            state: .working, substate: .tool, confidence: .low, evidence: "transcript: a tool call is open"),
    ]

    @Test("each source combination gives one state with a confidence and an evidence line", arguments: rows)
    func table(row: Row) {
        var observations: [AgentObservation] = []
        if let claim = row.claude { observations.append(claudeObservation(claim: claim)) }
        if let claim = row.herdr { observations.append(herdrObservation(session: "s1", claim: claim)) }
        var reducer = AgentReducer()
        let output = reducer.reduce(observations, now: t0, wallMs: wall0)
        #expect(output.agents.count == 1)
        guard let agent = output.agents.values.first else { return }
        #expect(agent.state == row.state)
        #expect(agent.substate == row.substate)
        #expect(agent.confidence == row.confidence)
        #expect(agent.evidence == row.evidence)
        #expect(!agent.evidence.isEmpty)
    }

    // MARK: - Never a trusted Idle without a trusted signal

    @Test("no combination of untrusted sources gives idle")
    func neverIdleWithoutTrustedSignal() {
        let states: [AgentState] = [.needsInput, .failed, .suspect, .working, .ready, .unknown, .idle, .ended]
        let substates: [AgentSubstate?] = [nil, .recent, .dormant]
        let confidences: [Confidence] = [.high, .medium, .low]
        let untrusted: [TrustTier] = [.screenText, .multiplexer]
        var checked = 0
        // Each pair of claims from the two untrusted levels, with each age of the turn end, and with the seen flag.
        for stateA in states {
            for stateB in states {
                for substate in substates {
                    for confidence in confidences {
                        for turnEndAge: Int64 in [0, 3_600_000, 48 * 3_600_000] {
                            for tierA in untrusted {
                                let a = StateClaim(
                                    state: stateA, substate: substate, confidence: confidence, evidence: "screen", tier: tierA,
                                    sinceMs: wall0 - turnEndAge)
                                let b = StateClaim(
                                    state: stateB, substate: substate, confidence: confidence, evidence: "pane", tier: .multiplexer,
                                    sinceMs: wall0 - turnEndAge)
                                var first = herdrObservation(claim: b)
                                first.facts.turnEndedMs = wall0 - turnEndAge
                                var second = herdrObservation(claim: a)
                                second.ref.adapter = "screen"
                                second.entityID = "screen:1"
                                var reducer = AgentReducer()
                                reducer.markSeen(agentID: "herdr:main/w1:p1", atMs: wall0)
                                // Two runs with the hold time between them, so a held state also shows.
                                _ = reducer.reduce([first, second], now: t0, wallMs: wall0)
                                reducer.markSeen(agentID: "herdr:main/w1:p1", atMs: wall0)
                                let output = reducer.reduce([first, second], now: t0 + 10_000, wallMs: wall0 + 10_000)
                                for agent in output.agents.values {
                                    #expect(agent.state != .idle, "idle from \(stateA) and \(stateB)")
                                    checked += 1
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(checked >= 3_000)
    }

    @Test("an agent with no claim that knows more is unknown, not idle")
    func noSignalIsUnknown() {
        var reducer = AgentReducer()
        let observation = claudeObservation(claim: .unknown("session file: no status field", tier: .firstParty))
        let output = reducer.reduce([observation], now: t0, wallMs: wall0)
        #expect(output.agents["cc:s1"]?.state == .unknown)
        #expect(output.agents["cc:s1"]?.confidence == .low)
        // The default record of the model also has no idle.
        #expect(AgentRecord().state == .unknown)
    }

    @Test("ready becomes idle only through a source that can prove idle")
    func readyOfHerdrNeverBecomesIdle() {
        var reducer = AgentReducer()
        var observation = herdrObservation(claim: herdr(.ready, confidence: .low, evidence: "herdr: agent_status done"))
        observation.facts.turnEndedMs = wall0 - 72 * 3_600_000
        _ = reducer.reduce([observation], now: t0, wallMs: wall0)
        reducer.markSeen(agentID: "herdr:main/w1:p1", atMs: wall0)
        let output = reducer.reduce([observation], now: t0 + 60_000, wallMs: wall0 + 60_000)
        #expect(output.agents["herdr:main/w1:p1"]?.state == .ready)
    }

    @Test("the trust levels that can prove idle are the transcript and each level above it")
    func tiersThatProveIdle() {
        let proving = TrustTier.allCases.filter(\.canProveIdle)
        #expect(proving == [.transcript, .processTable, .firstParty, .hook])
        #expect(TrustTier.allCases.filter(\.needsHold) == [.screenText, .multiplexer])
    }

    // MARK: - Seen and the 24 h rule

    @Test("the seen flag moves ready to idle recent, and a new turn end clears it")
    func seenFlag() {
        var reducer = AgentReducer()
        var facts = AgentFacts(title: "api-tests", harness: "claude-code", turnEndedMs: wall0 - 60_000)
        let ready = firstParty(.ready, .turnEnded, evidence: "session file: status idle", sinceMs: wall0 - 60_000)
        var output = reducer.reduce([claudeObservation(claim: ready, facts: facts)], now: t0, wallMs: wall0)
        #expect(output.agents["cc:s1"]?.state == .ready)
        #expect(output.agents["cc:s1"]?.flags.seen == false)
        #expect(output.agents["cc:s1"]?.sinceMs == wall0 - 60_000)

        reducer.markSeen(agentID: "cc:s1", atMs: wall0 + 5_000)
        output = reducer.reduce([claudeObservation(claim: ready, facts: facts)], now: t0 + 5_000, wallMs: wall0 + 5_000)
        #expect(output.agents["cc:s1"]?.state == .idle)
        #expect(output.agents["cc:s1"]?.substate == .recent)
        #expect(output.agents["cc:s1"]?.flags.seen == true)
        #expect(output.agents["cc:s1"]?.sinceMs == wall0 + 5_000)
        #expect(output.agents["cc:s1"]?.evidence == "session file: status idle; the user saw the result")

        // A new turn runs and ends: the old seen time is before the new turn end.
        facts.turnEndedMs = wall0 + 90_000
        let readyAgain = firstParty(.ready, .turnEnded, evidence: "session file: status idle", sinceMs: wall0 + 90_000)
        output = reducer.reduce([claudeObservation(claim: readyAgain, facts: facts)], now: t0 + 91_000, wallMs: wall0 + 91_000)
        #expect(output.agents["cc:s1"]?.state == .ready)
        #expect(output.agents["cc:s1"]?.flags.seen == false)
    }

    @Test("ready becomes idle dormant at 24 h, and the reducer asks for a wake at that time")
    func dormantRule() {
        var reducer = AgentReducer()
        let end = wall0 - 23 * 3_600_000
        let facts = AgentFacts(title: "api-tests", harness: "claude-code", turnEndedMs: end)
        let ready = firstParty(.ready, .turnEnded, evidence: "session file: status idle", sinceMs: end)
        var output = reducer.reduce([claudeObservation(claim: ready, facts: facts)], now: t0, wallMs: wall0)
        #expect(output.agents["cc:s1"]?.state == .ready)
        #expect(output.wakeAt == t0 + 3_600_000)

        output = reducer.reduce([claudeObservation(claim: ready, facts: facts)], now: t0 + 3_599_999, wallMs: wall0 + 3_599_999)
        #expect(output.agents["cc:s1"]?.state == .ready)
        output = reducer.reduce([claudeObservation(claim: ready, facts: facts)], now: t0 + 3_600_000, wallMs: wall0 + 3_600_000)
        #expect(output.agents["cc:s1"]?.state == .idle)
        #expect(output.agents["cc:s1"]?.substate == .dormant)
        #expect(output.agents["cc:s1"]?.sinceMs == end + AgentReducer.dormantAfterMs)
        #expect(output.wakeAt == nil)
    }

    // MARK: - The hold timer

    @Test("a state of herdr alone waits 2 s before it replaces another state")
    func holdTimer() {
        var reducer = AgentReducer()
        let working = herdrObservation(claim: herdr(.working, evidence: "herdr: agent_status working"))
        let done = herdrObservation(claim: herdr(.ready, confidence: .low, evidence: "herdr: agent_status done"))
        let id = "herdr:main/w1:p1"

        // The first sight applies at once.
        var output = reducer.reduce([working], now: t0, wallMs: wall0)
        #expect(output.agents[id]?.state == .working)
        #expect(output.wakeAt == nil)

        output = reducer.reduce([done], now: t0 + 1_000, wallMs: wall0 + 1_000)
        #expect(output.agents[id]?.state == .working)
        #expect(output.agents[id]?.evidence == "herdr: agent_status working")
        #expect(output.wakeAt == t0 + 3_000)

        output = reducer.reduce([done], now: t0 + 2_999, wallMs: wall0 + 2_999)
        #expect(output.agents[id]?.state == .working)
        #expect(output.wakeAt == t0 + 3_000)

        output = reducer.reduce([done], now: t0 + 3_000, wallMs: wall0 + 3_000)
        #expect(output.agents[id]?.state == .ready)
        #expect(output.agents[id]?.confidence == .low)
        #expect(output.agents[id]?.sinceMs == wall0 + 3_000)
        #expect(output.wakeAt == nil)
    }

    @Test("a flap inside the hold time does not show")
    func holdTimerFlap() {
        var reducer = AgentReducer()
        let working = herdrObservation(claim: herdr(.working, evidence: "herdr: agent_status working"))
        let done = herdrObservation(claim: herdr(.ready, confidence: .low, evidence: "herdr: agent_status done"))
        let id = "herdr:main/w1:p1"
        _ = reducer.reduce([working], now: t0, wallMs: wall0)
        _ = reducer.reduce([done], now: t0 + 500, wallMs: wall0 + 500)
        var output = reducer.reduce([working], now: t0 + 1_000, wallMs: wall0 + 1_000)
        #expect(output.agents[id]?.state == .working)
        #expect(output.wakeAt == nil)
        // The hold starts again at the next change.
        output = reducer.reduce([done], now: t0 + 1_500, wallMs: wall0 + 1_500)
        #expect(output.wakeAt == t0 + 3_500)
        output = reducer.reduce([done], now: t0 + 3_400, wallMs: wall0 + 3_400)
        #expect(output.agents[id]?.state == .working)
        output = reducer.reduce([done], now: t0 + 3_500, wallMs: wall0 + 3_500)
        #expect(output.agents[id]?.state == .ready)
        #expect(output.agents[id]?.sinceMs == wall0 + 3_500)
    }

    @Test("needs_input and failed of herdr alone apply at once")
    func holdTimerDoesNotDelayNeedsInput() {
        var reducer = AgentReducer()
        let id = "herdr:main/w1:p1"
        _ = reducer.reduce([herdrObservation(claim: herdr(.working))], now: t0, wallMs: wall0)
        var output = reducer.reduce(
            [herdrObservation(claim: herdr(.needsInput, .question, evidence: "herdr: agent_status blocked"))],
            now: t0 + 10, wallMs: wall0 + 10)
        #expect(output.agents[id]?.state == .needsInput)
        #expect(output.wakeAt == nil)
        output = reducer.reduce([herdrObservation(claim: herdr(.failed))], now: t0 + 20, wallMs: wall0 + 20)
        #expect(output.agents[id]?.state == .failed)
    }

    @Test("a first-party state applies at once")
    func firstPartyHasNoHold() {
        var reducer = AgentReducer()
        _ = reducer.reduce([claudeObservation(claim: firstParty(.working))], now: t0, wallMs: wall0)
        let output = reducer.reduce(
            [claudeObservation(claim: firstParty(.ready, .turnEnded, sinceMs: wall0 + 5))], now: t0 + 10, wallMs: wall0 + 10)
        #expect(output.agents["cc:s1"]?.state == .ready)
        #expect(output.agents["cc:s1"]?.sinceMs == wall0 + 5)
    }

    // MARK: - Since

    @Test("since belongs to the state: a new substate keeps it, a new state changes it")
    func sinceRule() {
        var reducer = AgentReducer()
        var output = reducer.reduce(
            [claudeObservation(claim: firstParty(.working, .thinking, sinceMs: wall0 - 9_000))], now: t0, wallMs: wall0)
        #expect(output.agents["cc:s1"]?.sinceMs == wall0 - 9_000)
        output = reducer.reduce(
            [claudeObservation(claim: firstParty(.working, .tool, sinceMs: wall0 + 100))], now: t0 + 200, wallMs: wall0 + 200)
        #expect(output.agents["cc:s1"]?.substate == .tool)
        #expect(output.agents["cc:s1"]?.sinceMs == wall0 - 9_000)
        // A claim with no time takes the wall time of the change.
        output = reducer.reduce(
            [claudeObservation(claim: firstParty(.needsInput, .permission))], now: t0 + 300, wallMs: wall0 + 300)
        #expect(output.agents["cc:s1"]?.sinceMs == wall0 + 300)
        // An agent that goes away and comes back starts with no memory.
        _ = reducer.reduce([], now: t0 + 400, wallMs: wall0 + 400)
        output = reducer.reduce([claudeObservation(claim: firstParty(.needsInput, .permission))], now: t0 + 500, wallMs: wall0 + 500)
        #expect(output.agents["cc:s1"]?.sinceMs == wall0 + 500)
    }

    // MARK: - The join

    @Test("observations join by session ID")
    func joinBySession() {
        var reducer = AgentReducer()
        let output = reducer.reduce(
            [
                herdrObservation(session: "s1", pids: [], claim: herdr(.working)),
                claudeObservation(session: "s1", pid: 100, claim: firstParty(.needsInput, .permission)),
            ], now: t0, wallMs: wall0)
        #expect(output.agents.count == 1)
        let agent = output.agents["cc:s1"]
        #expect(agent?.state == .needsInput)
        #expect(agent?.locator == AgentLocator(session: "main", workspace: "w1", tab: "w1:t1", pane: "w1:p1"))
        #expect(agent?.title == "api-tests")
        #expect(agent?.pid == 100)
        #expect(agent?.capabilities == [.timeline, .tokens])
    }

    @Test("observations join by pid when no session ID matches")
    func joinByPid() {
        var reducer = AgentReducer()
        let output = reducer.reduce(
            [
                claudeObservation(session: "s1", pid: 100, claim: firstParty(.working)),
                claudeObservation(session: "s2", pid: 200, cwd: "/home/dev/auth-fixes", claim: firstParty(.working)),
                herdrObservation(pane: "w1:p2", session: "other-id", pids: [150, 200], claim: herdr(.working)),
            ], now: t0, wallMs: wall0)
        #expect(output.agents.count == 2)
        #expect(output.agents["cc:s1"]?.locator == nil)
        #expect(output.agents["cc:s2"]?.locator?.pane == "w1:p2")
    }

    @Test("observations of two adapters join by pane")
    func joinByPane() {
        var reducer = AgentReducer()
        var other = herdrObservation(pane: "w1:p1", pids: [], claim: .unknown("no status", tier: .hook))
        other.ref.adapter = "hooks"
        other.entityID = "cc:s9"
        other.identity = .firstParty
        other.facts.locator = nil
        let output = reducer.reduce([other, herdrObservation(pane: "w1:p1", claim: herdr(.working))], now: t0, wallMs: wall0)
        #expect(output.agents.count == 1)
        #expect(output.agents["cc:s9"]?.locator?.pane == "w1:p1")
        #expect(output.agents["cc:s9"]?.state == .working)
    }

    @Test("a locator with unknown processes joins by cwd only when the match is the only one")
    func joinByCwd() {
        var reducer = AgentReducer()
        let locator = herdrObservation(pidsKnown: false, claim: herdr(.working))
        // One agent in the folder: join.
        var output = reducer.reduce([claudeObservation(claim: firstParty(.working)), locator], now: t0, wallMs: wall0)
        #expect(output.agents.count == 1)
        #expect(output.agents["cc:s1"]?.locator?.pane == "w1:p1")

        // Two agents in the folder: no join. The pane stays an agent of its own.
        reducer = AgentReducer()
        output = reducer.reduce(
            [
                claudeObservation(session: "s1", pid: 100, claim: firstParty(.working)),
                claudeObservation(session: "s2", pid: 200, claim: firstParty(.working)), locator,
            ], now: t0, wallMs: wall0)
        #expect(output.agents.count == 3)
        #expect(output.agents["cc:s1"]?.locator == nil)
        #expect(output.agents["cc:s2"]?.locator == nil)

        // The pane processes are known and none matches: no join.
        reducer = AgentReducer()
        output = reducer.reduce(
            [claudeObservation(claim: firstParty(.working)), herdrObservation(pids: [777], claim: herdr(.working))],
            now: t0, wallMs: wall0)
        #expect(output.agents.count == 2)

        // Another program in the pane: no join.
        reducer = AgentReducer()
        output = reducer.reduce(
            [claudeObservation(claim: firstParty(.working)), herdrObservation(pidsKnown: false, agent: "codex", claim: herdr(.working))],
            now: t0, wallMs: wall0)
        #expect(output.agents.count == 2)
    }

    @Test("two observations of one adapter never join")
    func sameAdapterNeverJoins() {
        var reducer = AgentReducer()
        let output = reducer.reduce(
            [
                claudeObservation(session: "s1", pid: 100, claim: firstParty(.working)),
                claudeObservation(session: "s2", pid: 100, claim: firstParty(.ended, .exited)),
                herdrObservation(pids: [100], claim: herdr(.working)),
            ], now: t0, wallMs: wall0)
        #expect(output.agents.count == 2)
        #expect(output.agents["cc:s1"]?.state == .working)
        #expect(output.agents["cc:s2"]?.state == .ended)
        // The pane joins one of them, and it does not make a third agent.
        #expect(output.agents.values.filter { $0.locator != nil }.count == 1)
    }

    @Test("the order of the observations does not change the output")
    func orderIndependence() {
        let observations = [
            claudeObservation(session: "s1", pid: 100, claim: firstParty(.working)),
            claudeObservation(session: "s2", pid: 200, cwd: "/home/dev/auth-fixes", claim: firstParty(.ready, .turnEnded)),
            claudeObservation(session: "s3", pid: 300, cwd: "/home/dev/worker", claim: .unknown("no status", tier: .firstParty)),
            herdrObservation(pane: "w1:p1", session: "s1", claim: herdr(.working)),
            herdrObservation(pane: "w1:p2", pids: [200], cwd: "/home/dev/auth-fixes", claim: herdr(.ready, confidence: .low)),
            herdrObservation(pane: "w2:p1", pidsKnown: false, cwd: "/home/dev/worker", claim: herdr(.needsInput, .question)),
            herdrObservation(pane: "w3:p1", pids: [900], cwd: "/home/dev/laptop", agent: "codex", claim: herdr(.working)),
        ]
        var reference = AgentReducer()
        let expected = reference.reduce(observations, now: t0, wallMs: wall0)
        #expect(expected.agents.count == 4)
        #expect(expected.agents["cc:s3"]?.state == .needsInput)
        var random = SeededRandom(seed: 7)
        for _ in 0..<50 {
            var shuffled = observations
            for index in shuffled.indices.reversed() where index > 0 {
                shuffled.swapAt(index, random.next(in: 0...index))
            }
            var reducer = AgentReducer()
            #expect(reducer.reduce(shuffled, now: t0, wallMs: wall0) == expected)
        }
    }

    @Test("a session of the desktop app keeps only the capabilities available to desktop sessions")
    func desktopCapabilities() {
        var reducer = AgentReducer()
        let facts = AgentFacts(
            title: "auth-fixes", harness: "claude-code", entrypoint: .desktop,
            capabilities: [.attach, .prompt, .timeline, .interrupt, .tokens, .terminate, .approve, .answer])
        let output = reducer.reduce([claudeObservation(claim: firstParty(.working), facts: facts)], now: t0, wallMs: wall0)
        #expect(output.agents["cc:s1"]?.capabilities == [.approve, .timeline, .tokens])
        #expect(output.agents["cc:s1"]?.entrypoint == .desktop)
    }
}

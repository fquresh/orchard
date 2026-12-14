import OrchCore
import Testing

@testable import OrchardDaemonCore

/// The engine opens and closes items as the agent records change over time.
@Suite("Attention engine")
struct AttentionEngineTests {
    @Test("the daemon uses flat process CPU to report a high-confidence stall")
    func daemonCPUStall() throws {
        let home = AgentHome()
        home.dir.makeDir(".hermes")
        let now = Double(home.now) / 1_000
        HermesFixture.create(
            home.dir.sub(".hermes/state.db"),
            sessions: [.init(id: "silent", title: "Silent", startedS: now, activityS: now, activity: "thinking")],
            messages: [], leases: [("silent", "pid=1504:turn=1")])
        home.startAgent("hermes", pid: 1_504, arguments: ["python3", "/Users/dev/.hermes/hermes-agent/run.py"])
        home.lister.setCPU(pid: 1_504, ms: 123)
        let session = HermesAdapter(home: home.home, census: home.census, clock: home.clock)
        let process = ProcessAdapter(census: home.census)
        let live = try #require(session.refresh().observations.first)
        #expect(live.claim.state == .working)
        #expect(live.facts.cpuMs == 123)
        #expect(process.refresh().observations.first?.facts.cpuMs == 123)
        let engine = DaemonEngine(
            machine: .init(id: "machine", host: "test", os: "test"),
            adapters: [session, process], git: nil, clock: home.clock)
        _ = engine.tick()
        home.clock.advance(ms: AttentionThresholds.stallMs + 1)
        for change in engine.tick().changes {
            guard case .put(let key, let fields) = change, key.kind == EntityKind.attention,
                fields["agent"] == "hermes:silent", fields["request"]?["rule"] == "stall"
            else { continue }
            #expect(fields["confidence"] == "high")
            return
        }
        Issue.record("Missing stall for the silent Hermes session")
    }


    @Test("a permission request opens a blocked item with its actions, and the item closes when the request ends")
    func permission() {
        let engine = Rig()
        let start = attentionT0
        let waiting = attentionObservation(
            state: .needsInput, substate: .permission, evidence: "Bash: swift test", sinceMs: start - 4 * attentionMinute)
        let changes = engine.evaluate([waiting], nowMs: start)
        #expect(summary(changes) == ["opened permission"])
        let item = changes[0].item
        #expect(item.id == "att:1")
        #expect(item.priority == .blocked)
        #expect(item.openedMs == start - 4 * attentionMinute)
        #expect(item.reason == "Bash: swift test")
        #expect(item.actions == [.approve, .deny, .answer, .snooze, .mute])
        // The same record again changes nothing.
        #expect(engine.evaluate([waiting], nowMs: start + attentionMinute).isEmpty)
        let working = attentionObservation(state: .working, lastEventMs: start + 2 * attentionMinute)
        #expect(summary(engine.evaluate([working], nowMs: start + 2 * attentionMinute)) == ["closed permission"])
        #expect(engine.items.isEmpty)
    }

    @Test("a question and a plan approval map to their kinds")
    func questionAndPlan() {
        let engine = Rig()
        let changes = engine.evaluate(
            [
                attentionObservation("cc:q", state: .needsInput, substate: .question, sinceMs: attentionT0),
                attentionObservation("cc:p", state: .needsInput, substate: .plan, sinceMs: attentionT0),
            ], nowMs: attentionT0)
        #expect(summary(changes) == ["opened question", "opened plan"])
        #expect(changes[0].item.reason == "Waits for your answer")
        #expect(changes[1].item.reason == "Waits for plan approval")
        #expect(changes[0].item.id == "att:1")
        #expect(changes[1].item.id == "att:2")
    }

    @Test("the actions follow the capabilities of the agent")
    func capabilitiesFilter() {
        let engine = Rig()
        let readOnly = attentionObservation(
            state: .needsInput, substate: .permission, sinceMs: attentionT0, capabilities: [.timeline])
        let item = engine.evaluate([readOnly], nowMs: attentionT0).first?.item
        #expect(item?.actions == [.snooze, .mute])
        let other = Rig()
        let failed = attentionObservation(state: .failed, substate: .auth, sinceMs: attentionT0, capabilities: [.prompt])
        #expect(other.evaluate([failed], nowMs: attentionT0).first?.item.actions == [.retry, .acknowledge, .snooze, .mute])
    }

    @Test("a failure opens a broken item with the buttons of its substate, and it closes at a new turn")
    func failure() {
        let engine = Rig()
        let failed = attentionObservation(
            state: .failed, substate: .crashed, evidence: "The process died", sinceMs: attentionT0)
        let changes = engine.evaluate([failed], nowMs: attentionT0 + attentionMinute)
        #expect(summary(changes) == ["opened failure"])
        #expect(changes[0].item.priority == .broken)
        #expect(changes[0].item.actions == [.resume, .open, .acknowledge, .snooze, .mute])
        let next = attentionObservation(state: .working, lastEventMs: attentionT0 + 2 * attentionMinute)
        #expect(summary(engine.evaluate([next], nowMs: attentionT0 + 2 * attentionMinute)) == ["closed failure"])
    }

    @Test("an ended agent has no item, and its item closes when it ends")
    func endedAgent() {
        let engine = Rig()
        let ended = attentionObservation(state: .ended, substate: .exited, sinceMs: attentionT0, tail: "Password:")
        #expect(engine.evaluate([ended], nowMs: attentionT0).isEmpty)
        #expect(engine.evaluate([ended], nowMs: attentionT0 + attentionMinute).isEmpty)
        #expect(engine.items.isEmpty)

        let other = Rig()
        _ = other.evaluate([attentionObservation(state: .needsInput, substate: .permission, sinceMs: attentionT0)], nowMs: attentionT0)
        #expect(other.items.count == 1)
        let killed = attentionObservation(state: .ended, substate: .killed, sinceMs: attentionT0 + attentionMinute)
        #expect(summary(other.evaluate([killed], nowMs: attentionT0 + attentionMinute)) == ["closed permission"])
        #expect(other.items.isEmpty)
        #expect(other.queue(nowMs: attentionT0 + attentionMinute).count == 0)
    }

    @Test("an agent that is missing from the evaluation loses its item")
    func vanishedAgent() {
        let engine = Rig()
        _ = engine.evaluate([attentionObservation(state: .needsInput, substate: .question, sinceMs: attentionT0)], nowMs: attentionT0)
        #expect(summary(engine.evaluate([], nowMs: attentionT0 + attentionMinute)) == ["closed question"])
    }

    @Test("a request ranks before a stall: no suspect item while the agent waits for the user")
    func requestBeatsStall() {
        let engine = Rig()
        let start = attentionT0
        let late = start + 3 * AttentionThresholds.stallMs
        let waiting = attentionObservation(
            state: .needsInput, substate: .permission, sinceMs: start, lastEventMs: start, cpuMs: 1)
        _ = engine.evaluate([waiting], nowMs: start)
        _ = engine.evaluate([waiting], nowMs: late)
        #expect(engine.items.map(\.kind) == [.permission])
    }

    @Test("a hidden prompt ranks before a stall, and a loop with higher confidence ranks before a stall")
    func ranking() {
        let engine = Rig()
        let start = attentionT0
        let tail = "Password:"
        let first = attentionObservation(lastEventMs: start, cpuMs: 1, tail: tail, child: "sudo")
        _ = engine.evaluate([first], nowMs: start)
        let late = start + AttentionThresholds.stallMs
        _ = engine.evaluate([first], nowMs: late)
        #expect(engine.items.map(\.kind) == [.password])

        let loopFirst = Rig()
        let calls = (0..<5).map { shellCall("c\($0)", "swift test", at: start + Int64($0) * 1_000) }
        let obs = attentionObservation(sinceMs: start, lastEventMs: start, calls: calls)
        // No CPU source: the stall has medium confidence, the loop has medium confidence, and the loop wins the tie.
        let changes = loopFirst.evaluate([obs], nowMs: start + AttentionThresholds.stallMs)
        #expect(changes.first?.item.rule == "loop")
        // With a flat CPU counter the stall has high confidence and wins.
        let stallFirst = Rig()
        let withCpu = attentionObservation(sinceMs: start, lastEventMs: start, cpuMs: 7, calls: calls)
        _ = stallFirst.evaluate([withCpu], nowMs: start)
        let wins = stallFirst.evaluate(
            [attentionObservation(sinceMs: start, lastEventMs: start, cpuMs: 7)], nowMs: start + AttentionThresholds.stallMs)
        // The loop item opened first. The stall item replaces it.
        #expect(summary(wins) == ["closed suspect", "opened suspect"])
        #expect(wins.last?.item.rule == "stall")
    }

    @Test("a suspect item that changes kind closes the old item and opens a new one")
    func kindChange() {
        let engine = Rig()
        let start = attentionT0
        let stalled = attentionObservation(sinceMs: start, lastEventMs: start)
        _ = engine.evaluate([stalled], nowMs: start + AttentionThresholds.stallMs)
        #expect(engine.item(for: "cc:a1")?.substate == .stall)
        let calls = (0..<5).map { shellCall("c\($0)", "swift test", at: start + 9 * attentionMinute + Int64($0)) }
        let looping = attentionObservation(sinceMs: start, lastEventMs: start, calls: calls)
        let changes = engine.evaluate([looping], nowMs: start + AttentionThresholds.stallMs + 1_000)
        // Both rules have medium confidence, and the loop wins the tie, so the item changes from stall to loop.
        #expect(summary(changes) == ["closed suspect", "opened suspect"])
        #expect(changes[0].item.substate == .stall)
        #expect(changes[1].item.substate == .loop)
        #expect(changes[1].item.id == "att:2")
    }

    @Test("the reason text updates in place with the same item ID, and the revision stays")
    func reasonUpdates() {
        let engine = Rig()
        let start = attentionT0
        let obs = attentionObservation(sinceMs: start, lastEventMs: start)
        _ = engine.evaluate([obs], nowMs: start + 10 * attentionMinute)
        let changes = engine.evaluate([obs], nowMs: start + 11 * attentionMinute)
        #expect(summary(changes) == ["updated suspect"])
        #expect(changes[0].item.reason == "Stalled? no event for 11 min")
        #expect(changes[0].item.id == "att:1")
        #expect(changes[0].item.revision == 0)
        #expect(engine.evaluate([obs], nowMs: start + 11 * attentionMinute + 5_000).isEmpty)
    }

    @Test("a suspect state from an adapter opens an item, and a low confidence stays out of the queue")
    func adapterSuspect() {
        let engine = Rig()
        let medium = attentionObservation(
            "cc:m", state: .suspect, substate: .drift, confidence: .medium, evidence: "Edit outside the worktree", sinceMs: attentionT0)
        let low = attentionObservation("cc:l", state: .suspect, substate: .burn, confidence: .low, sinceMs: attentionT0)
        let changes = engine.evaluate([medium, low], nowMs: attentionT0)
        #expect(summary(changes) == ["opened suspect"])
        #expect(changes[0].item.agent == "cc:m")
        #expect(changes[0].item.priority == .review)
        #expect(changes[0].item.actions == [.interrupt, .open, .notStuck, .snooze, .mute])
    }

    @Test("Not Stuck closes the suspect item, writes feedback and keeps the heuristic off until the next turn")
    func notStuck() {
        let engine = Rig()
        let start = attentionT0
        let obs = attentionObservation(sinceMs: start, lastEventMs: start, progress: progressWith(turns: 1))
        _ = engine.evaluate([obs], nowMs: start + AttentionThresholds.stallMs)
        let closed = engine.notStuck(agent: "cc:a1", nowMs: start + AttentionThresholds.stallMs)
        #expect(closed.map { summary([$0]) } == ["closed suspect"])
        #expect(engine.items.isEmpty)
        let feedback = engine.takeFeedback()
        #expect(feedback.count == 1)
        #expect(feedback.first?.rule == "stall")
        #expect(engine.takeFeedback().isEmpty)
        // The stall does not return in the same turn.
        #expect(engine.evaluate([obs], nowMs: start + 2 * AttentionThresholds.stallMs).isEmpty)
        // A new turn lifts the mark. The agent works again and stalls again.
        let next = start + 2 * AttentionThresholds.stallMs
        let turn2 = attentionObservation(sinceMs: next, lastEventMs: next, progress: progressWith(turns: 2))
        #expect(engine.evaluate([turn2], nowMs: next).isEmpty)
        #expect(summary(engine.evaluate([turn2], nowMs: next + AttentionThresholds.stallMs)) == ["opened suspect"])
    }

    @Test("Not Stuck does nothing for a request or an agent with no item")
    func notStuckNothing() {
        let engine = Rig()
        #expect(engine.notStuck(agent: "cc:a1", nowMs: attentionT0) == nil)
        _ = engine.evaluate([attentionObservation(state: .needsInput, substate: .permission, sinceMs: attentionT0)], nowMs: attentionT0)
        #expect(engine.notStuck(agent: "cc:a1", nowMs: attentionT0) == nil)
        #expect(engine.items.count == 1)
        #expect(engine.takeFeedback().isEmpty)
    }

    @Test("the queue ranks by tier and age, and counts only active items")
    func queueRanking() {
        let engine = Rig()
        let start = attentionT0
        let observations = [
            attentionObservation("cc:review", state: .suspect, substate: .drift, confidence: .medium, sinceMs: start - 9 * attentionMinute),
            attentionObservation("cc:broken", state: .failed, substate: .api, sinceMs: start - 5 * attentionMinute),
            attentionObservation("cc:new", state: .needsInput, substate: .question, sinceMs: start - attentionMinute),
            attentionObservation("cc:old", state: .needsInput, substate: .permission, sinceMs: start - 4 * attentionMinute),
        ]
        _ = engine.evaluate(observations, nowMs: start)
        let queue = engine.queue(nowMs: start)
        #expect(queue.active.map(\.agent) == ["cc:old", "cc:new", "cc:broken", "cc:review"])
        #expect(queue.count == 4)
    }

    @Test("snooze, seen and mute move items between the groups of the queue")
    func queueGroups() {
        let engine = Rig()
        let start = attentionT0
        let observations = [
            attentionObservation("cc:a", state: .needsInput, substate: .permission, sinceMs: start),
            attentionObservation("cc:b", state: .failed, substate: .api, sinceMs: start),
            attentionObservation("cc:c", state: .suspect, substate: .drift, confidence: .medium, sinceMs: start),
            attentionObservation("cc:d", state: .needsInput, substate: .question, sinceMs: start),
        ]
        _ = engine.evaluate(observations, nowMs: start)
        #expect(engine.snooze(agent: "cc:a", span: .fifteenMinutes, nowMs: start))
        #expect(engine.markSeen(agent: "cc:b"))
        #expect(!engine.markSeen(agent: "cc:d"))
        engine.setMuted(agent: "cc:c", true)
        var queue = engine.queue(nowMs: start + attentionMinute)
        #expect(queue.active.map(\.agent) == ["cc:d"])
        #expect(queue.snoozed.map(\.agent) == ["cc:a"])
        #expect(queue.seen.map(\.agent) == ["cc:b"])
        #expect(queue.muted.map(\.agent) == ["cc:c"])
        #expect(queue.count == 1)
        // After 15 min the snoozed request returns.
        queue = engine.queue(nowMs: start + 15 * attentionMinute)
        #expect(queue.active.map(\.agent) == ["cc:a", "cc:d"])
    }

    @Test("a mute flag in the agent record hides the item")
    func recordMuteFlag() {
        let engine = Rig()
        let obs = attentionObservation(
            state: .needsInput, substate: .permission, sinceMs: attentionT0, flags: AgentFlags(muted: true))
        _ = engine.evaluate([obs], nowMs: attentionT0)
        #expect(engine.queue(nowMs: attentionT0).muted.count == 1)
        #expect(engine.queue(nowMs: attentionT0).count == 0)
    }

    @Test("a snooze of an item ends with the item: the next item of the agent shows at once")
    func snoozeDoesNotCarryOver() {
        let engine = Rig()
        let start = attentionT0
        _ = engine.evaluate([attentionObservation(state: .needsInput, substate: .question, sinceMs: start)], nowMs: start)
        _ = engine.snooze(agent: "cc:a1", span: .oneHour, nowMs: start)
        #expect(engine.queue(nowMs: start).count == 0)
        let next = attentionObservation(state: .needsInput, substate: .permission, sinceMs: start + attentionMinute)
        _ = engine.evaluate([next], nowMs: start + attentionMinute)
        #expect(engine.queue(nowMs: start + attentionMinute).count == 1)
    }

    @Test("the memory has a fixed limit: a flood of calls and many agents stay bounded")
    func boundedMemory() {
        let engine = Rig()
        let start = attentionT0
        let flood = (0..<5_000).map { shellCall("c\($0)", "cmd \($0)", at: start + Int64($0)) }
        let obs = attentionObservation(lastEventMs: start + 5_000, calls: flood)
        #expect(engine.evaluate([obs], nowMs: start + 5_000).isEmpty)
        #expect(engine.items.isEmpty)
    }

    @Test("a hostile reason text is cut to one line of the limit")
    func hostileText() {
        let engine = Rig()
        let text = "line one\nline two\u{1B}[31m " + String(repeating: "x", count: 5_000)
        let obs = attentionObservation(state: .failed, substate: .api, evidence: text, sinceMs: attentionT0)
        let item = engine.evaluate([obs], nowMs: attentionT0).first?.item
        #expect(item.map { $0.reason.count <= AttentionThresholds.evidenceCharacters } == true)
        #expect(item?.reason.contains("\n") == false)
    }
}

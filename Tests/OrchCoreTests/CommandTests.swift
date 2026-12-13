import OrchCore
import Testing

private func cmd(_ id: String, epoch: String = "e1", ageMs: Int64 = 100, pre: Precondition? = nil) -> Cmd {
    Cmd(id: id, epoch: epoch, ageMs: ageMs, target: agentKey("a"), action: CommandAction.agentApprove, pre: pre)
}

private func sampleStore() -> EntityStore {
    var store = EntityStore(epoch: "e1")
    _ = store.apply([.put(agentKey("a"), data: ["n": 1]), .put(EntityKey(kind: "attention", id: "att:1"), data: [:])])
    return store
}

@Suite("Command ledger (daemon side)")
struct CommandLedgerTests {
    @Test("a new command gets an ack and runs; its result is stored")
    func happyPath() {
        let store = sampleStore()
        var ledger = CommandLedger()
        let decision = ledger.receive(cmd("c1"), from: "app", store: store, now: .zero)
        #expect(decision == .run(ack: .cmdAck(CmdAck(id: "c1", dup: false))))
        #expect(ledger.runningCount == 1)
        let routed = ledger.finish(id: "c1", reply: .ok, head: 7, now: Instant(milliseconds: 50))
        #expect(routed == CommandLedger.Routed(instance: "app", result: CmdResult(id: "c1", status: .ok, atSeq: 7)))
        #expect(ledger.runningCount == 0)
        #expect(ledger.count == 1)
    }

    @Test("running commands have a limit for each client and in total; a command above it gets too_many_running")
    func runningLimits() {
        let store = sampleStore()
        var ledger = CommandLedger()
        let perClient = Limits.standard.maxRunningCommandsPerClient
        let total = Limits.standard.maxRunningCommands
        func runs(_ decision: CommandLedger.Decision) -> Bool {
            if case .run = decision { return true }
            return false
        }
        let tooMany = CmdResult(id: "a-extra", status: .rejected, code: CommandCode.tooManyRunning)
        for index in 0..<perClient {
            #expect(runs(ledger.receive(cmd("a-\(index)"), from: "app-a", store: store, now: .zero)))
        }
        #expect(ledger.receive(cmd("a-extra"), from: "app-a", store: store, now: .zero) == .reply([.cmdResult(tooMany)]))
        // A second delivery of a running command still gets dup: it does not run again.
        #expect(ledger.receive(cmd("a-0"), from: "app-a", store: store, now: .zero) == .reply([.cmdAck(CmdAck(id: "a-0", dup: true))]))
        var instance = 0
        while ledger.runningCount < total {
            instance += 1
            for index in 0..<perClient where ledger.runningCount < total {
                #expect(runs(ledger.receive(cmd("c\(instance)-\(index)"), from: "app-\(instance)", store: store, now: .zero)))
            }
        }
        #expect(ledger.runningCount == total)
        var full = tooMany
        full.id = "late"
        #expect(ledger.receive(cmd("late"), from: "app-new", store: store, now: .zero) == .reply([.cmdResult(full)]))
        // The rejected command left no entry: it runs when a place is free.
        _ = ledger.finish(id: "a-0", reply: .ok, head: 1, now: .zero)
        #expect(runs(ledger.receive(cmd("late"), from: "app-new", store: store, now: .zero)))
        #expect(ledger.receive(cmd("a-extra"), from: "app-a", store: store, now: .zero) == .reply([.cmdResult(tooMany)]))
    }

    @Test("a second delivery gets dup and the stored result, and nothing runs again")
    func duplicate() {
        let store = sampleStore()
        var ledger = CommandLedger()
        _ = ledger.receive(cmd("c1"), from: "app", store: store, now: .zero)
        // The command still runs: only the ack goes out.
        #expect(ledger.receive(cmd("c1", ageMs: 900), from: "app", store: store, now: Instant(milliseconds: 800))
            == .reply([.cmdAck(CmdAck(id: "c1", dup: true))]))
        _ = ledger.finish(id: "c1", reply: .failed(code: "herdr_error", detail: ["exit": 2]), head: 9, now: Instant(milliseconds: 900))
        let again = ledger.receive(cmd("c1", ageMs: 20_900), from: "app-2", store: store, now: Instant(milliseconds: 20_000))
        #expect(again == .reply([
            .cmdAck(CmdAck(id: "c1", dup: true)),
            .cmdResult(CmdResult(id: "c1", status: .failed, code: "herdr_error", detail: ["exit": 2])),
        ]))
        // A second finish for the same id changes nothing.
        #expect(ledger.finish(id: "c1", reply: .ok, head: 10, now: Instant(milliseconds: 21_000)) == nil)
    }

    @Test("a command of an old epoch is rejected and leaves no entry")
    func staleEpoch() {
        let store = sampleStore()
        var ledger = CommandLedger()
        #expect(ledger.receive(cmd("c1", epoch: "e0"), from: "app", store: store, now: .zero)
            == .reply([.cmdResult(CmdResult(id: "c1", status: .rejected, code: CommandCode.staleEpoch))]))
        #expect(ledger.count == 0)
    }

    @Test("a command above the age limit is rejected; the limit itself passes")
    func expired() {
        let store = sampleStore()
        var ledger = CommandLedger()
        let rejected = CmdResult(id: "old", status: .rejected, code: CommandCode.expired)
        #expect(ledger.receive(cmd("old", ageMs: 30_001), from: "app", store: store, now: .zero) == .reply([.cmdResult(rejected)]))
        // The result is stored: a second delivery gets it again.
        #expect(ledger.receive(cmd("old", ageMs: 10), from: "app", store: store, now: .zero)
            == .reply([.cmdAck(CmdAck(id: "old", dup: true)), .cmdResult(rejected)]))
        #expect(ledger.receive(cmd("edge", ageMs: 30_000), from: "app", store: store, now: .zero)
            == .run(ack: .cmdAck(CmdAck(id: "edge", dup: false))))
    }

    @Test("a false precondition is rejected with the current rev")
    func precondition() {
        let store = sampleStore()
        var ledger = CommandLedger()
        let attention = EntityKey(kind: "attention", id: "att:1")
        let wrongRev = ledger.receive(cmd("c1", pre: Precondition(key: attention, rev: 1)), from: "app", store: store, now: .zero)
        #expect(wrongRev == .reply([
            .cmdAck(CmdAck(id: "c1", dup: false)),
            .cmdResult(CmdResult(id: "c1", status: .rejected, code: CommandCode.preconditionFailed, detail: ["rev": 2])),
        ]))
        let absent = ledger.receive(
            cmd("c2", pre: Precondition(key: EntityKey(kind: "attention", id: "att:9"), rev: 1)), from: "app", store: store, now: .zero)
        #expect(absent == .reply([
            .cmdAck(CmdAck(id: "c2", dup: false)),
            .cmdResult(CmdResult(id: "c2", status: .rejected, code: CommandCode.preconditionFailed, detail: ["rev": nil])),
        ]))
        #expect(ledger.receive(cmd("c3", pre: Precondition(key: attention, rev: 2)), from: "app", store: store, now: .zero)
            == .run(ack: .cmdAck(CmdAck(id: "c3", dup: false))))
        #expect(ledger.runningCount == 1)
    }

    @Test("an action past its timeout ends as failed, and a late result is dropped")
    func actionTimeout() {
        let store = sampleStore()
        var ledger = CommandLedger()
        _ = ledger.receive(cmd("c1"), from: "app", store: store, now: .zero)
        #expect(ledger.nextDeadline == Instant(milliseconds: 25_000))
        #expect(ledger.expire(now: Instant(milliseconds: 24_999)).isEmpty)
        let routed = ledger.expire(now: Instant(milliseconds: 25_000))
        #expect(routed == [CommandLedger.Routed(instance: "app", result: CmdResult(id: "c1", status: .failed, code: CommandCode.timeout))])
        #expect(ledger.finish(id: "c1", reply: .ok, head: 3, now: Instant(milliseconds: 26_000)) == nil)
        #expect(ledger.runningCount == 0)
    }

    @Test("a dedup entry stays for 10 minutes after its result")
    func entryLife() {
        let store = sampleStore()
        var ledger = CommandLedger()
        _ = ledger.receive(cmd("c1"), from: "app", store: store, now: .zero)
        _ = ledger.finish(id: "c1", reply: .ok, head: 3, now: Instant(milliseconds: 1_000))
        _ = ledger.expire(now: Instant(milliseconds: 600_999))
        #expect(ledger.count == 1)
        _ = ledger.expire(now: Instant(milliseconds: 601_000))
        #expect(ledger.count == 0)
        #expect(ledger.nextDeadline == nil)
    }

    @Test("a table that is full of running entries rejects with busy")
    func busy() {
        var limits = Limits()
        limits.dedupEntries = 3
        let store = sampleStore()
        var ledger = CommandLedger(limits: limits)
        for index in 0..<3 { _ = ledger.receive(cmd("c\(index)"), from: "app", store: store, now: .zero) }
        #expect(ledger.receive(cmd("c3"), from: "app", store: store, now: Instant(milliseconds: 10))
            == .reply([.cmdResult(CmdResult(id: "c3", status: .rejected, code: CommandCode.busy))]))
        // A finished entry must stay while a second delivery of its command can pass the age check.
        _ = ledger.finish(id: "c0", reply: .ok, head: 3, now: Instant(milliseconds: 100))
        #expect(ledger.receive(cmd("c4"), from: "app", store: store, now: Instant(milliseconds: 30_000))
            == .reply([.cmdResult(CmdResult(id: "c4", status: .rejected, code: CommandCode.busy))]))
        // After the age limit it gives its place to a new command.
        #expect(ledger.receive(cmd("c5"), from: "app", store: store, now: Instant(milliseconds: 30_001))
            == .run(ack: .cmdAck(CmdAck(id: "c5", dup: false))))
        #expect(ledger.count == 3)
    }

    @Test("a command with a bad id gets an error and does not run")
    func badID() {
        let store = sampleStore()
        var ledger = CommandLedger()
        for id in ["", String(repeating: "x", count: 129)] {
            guard case .reply(let messages) = ledger.receive(cmd(id), from: "app", store: store, now: .zero),
                case .error(let error) = messages.first
            else {
                Issue.record("no error for id of \(id.count) bytes")
                continue
            }
            #expect(error.code == .badMessage)
        }
        #expect(ledger.count == 0)
    }

    @Test("a handler status that a daemon must not send becomes failed")
    func badHandlerStatus() {
        let store = sampleStore()
        var ledger = CommandLedger()
        _ = ledger.receive(cmd("c1"), from: "app", store: store, now: .zero)
        let routed = ledger.finish(id: "c1", reply: CommandReply(status: .indeterminate), head: 1, now: .zero)
        #expect(routed?.result.status == .failed)
    }
}

@Suite("Command tracker (client side)")
struct CommandTrackerTests {
    static let command = Command(action: CommandAction.agentApprove, target: agentKey("a"), args: ["scope": "once"])

    @Test("ack, then result: the command is final")
    func happyPath() {
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        let sent = tracker.submit(Self.command, id: "c1", epoch: "e1", now: Instant(milliseconds: 10))
        #expect(sent == Cmd(id: "c1", epoch: "e1", ageMs: 0, target: agentKey("a"), action: "agent.approve", args: ["scope": "once"]))
        #expect(tracker.nextDeadline == Instant(milliseconds: 3_010))
        tracker.ack(CmdAck(id: "c1", dup: false))
        #expect(tracker.nextDeadline == Instant(milliseconds: 30_010))
        let outcome = tracker.result(CmdResult(id: "c1", status: .ok, atSeq: 9))
        #expect(outcome == CommandOutcome(id: "c1", status: .ok, atSeq: 9))
        #expect(tracker.pendingCount == 0)
        #expect(tracker.nextDeadline == nil)
        #expect(tracker.result(CmdResult(id: "c1", status: .ok)) == nil)
    }

    @Test("no ack in 3 s asks for one suspect check and does not fail the command")
    func ackTimeout() {
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        _ = tracker.submit(Self.command, id: "c1", epoch: "e1", now: .zero)
        #expect(tracker.tick(now: Instant(milliseconds: 2_999)).isEmpty)
        #expect(tracker.tick(now: Instant(milliseconds: 3_000)).suspect)
        #expect(tracker.tick(now: Instant(milliseconds: 3_500)).isEmpty)
        #expect(tracker.pendingCount == 1)
    }

    @Test("no result in 30 s sends one query; 5 s more gives indeterminate; a late result replaces it")
    func resultTimeout() {
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        _ = tracker.submit(Self.command, id: "c1", epoch: "e1", now: .zero)
        tracker.ack(CmdAck(id: "c1", dup: false))
        #expect(tracker.tick(now: Instant(milliseconds: 29_999)).isEmpty)
        let query = tracker.tick(now: Instant(milliseconds: 30_000))
        #expect(query.send.map(\.id) == ["c1"])
        #expect(query.send.first?.ageMs == 30_000)
        #expect(tracker.nextDeadline == Instant(milliseconds: 35_000))
        #expect(tracker.tick(now: Instant(milliseconds: 34_999)).isEmpty)
        let end = tracker.tick(now: Instant(milliseconds: 35_000))
        #expect(end.outcomes == [CommandOutcome(id: "c1", status: .indeterminate, code: CommandCode.noResult)])
        #expect(tracker.pendingCount == 0)
        let late = tracker.result(CmdResult(id: "c1", status: .ok, atSeq: 4))
        #expect(late == CommandOutcome(id: "c1", status: .ok, atSeq: 4, replacesIndeterminate: true))
        #expect(tracker.result(CmdResult(id: "c1", status: .ok, atSeq: 4)) == nil)
    }

    @Test("the tracker forgets an indeterminate command after 10 minutes")
    func indeterminateLife() {
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        _ = tracker.submit(Self.command, id: "c1", epoch: "e1", now: .zero)
        _ = tracker.tick(now: Instant(milliseconds: 30_000))
        _ = tracker.tick(now: Instant(milliseconds: 35_000))
        #expect(tracker.nextDeadline == Instant(milliseconds: 635_000))
        _ = tracker.tick(now: Instant(milliseconds: 635_000))
        #expect(tracker.nextDeadline == nil)
        #expect(tracker.result(CmdResult(id: "c1", status: .ok)) == nil)
    }

    @Test("after a reconnect in the same epoch, each open command goes out again with the same id and its age")
    func resendAfterReconnect() {
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        _ = tracker.submit(Self.command, id: "young", epoch: "e1", now: Instant(milliseconds: 10_000))
        _ = tracker.submit(Self.command, id: "old", epoch: "e1", now: Instant(milliseconds: 1_000))
        tracker.linkLost()
        let actions = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: Instant(milliseconds: 31_001))
        // The old one is above the age limit. The daemon cannot run it; it answers with the result or with `expired`.
        #expect(actions.send.map(\.id) == ["young", "old"])
        #expect(actions.send.map(\.ageMs) == [21_001, 30_001])
        #expect(actions.outcomes.isEmpty)
        // The old one went out as a query: with no answer in 5 s it ends as indeterminate.
        #expect({ tracker.tick(now: Instant(milliseconds: 36_000)) }().outcomes.isEmpty)
        let late = tracker.tick(now: Instant(milliseconds: 36_001))
        #expect(late.outcomes == [CommandOutcome(id: "old", status: .indeterminate, code: CommandCode.noResult)])
        #expect(tracker.pendingCount == 1)
    }

    @Test("a command that ended as indeterminate goes out one time on each new link, and the answer replaces that state")
    func queryAfterIndeterminate() {
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        _ = tracker.submit(Self.command, id: "c1", epoch: "e1", now: .zero)
        tracker.linkLost()
        #expect({ tracker.tick(now: Instant(milliseconds: 35_000)) }().outcomes.map(\.status) == [.indeterminate])
        #expect(tracker.pendingCount == 0)
        #expect(tracker.isTracking(id: "c1"))
        // The link returns: one query with the age of the command.
        let first = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: Instant(milliseconds: 50_000))
        #expect(first.send.map(\.id) == ["c1"])
        #expect(first.send.first?.ageMs == 50_000)
        #expect(first.outcomes.isEmpty)
        // No answer, and the link drops: the next link asks one more time.
        tracker.linkLost()
        let second = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: Instant(milliseconds: 60_000))
        #expect(second.send.map(\.id) == ["c1"])
        let outcome = tracker.result(CmdResult(id: "c1", status: .rejected, code: CommandCode.expired))
        #expect(outcome == CommandOutcome(id: "c1", status: .rejected, code: CommandCode.expired, replacesIndeterminate: true))
        #expect(!tracker.isTracking(id: "c1"))
        tracker.linkLost()
        #expect({ tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: Instant(milliseconds: 70_000)) }().isEmpty)
    }

    @Test("the tracker sends no query when the daemon cannot hold the result any more, or has a new epoch")
    func noLateQuery() {
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        _ = tracker.submit(Self.command, id: "c1", epoch: "e1", now: .zero)
        _ = tracker.submit(Self.command, id: "c2", epoch: "e1", now: .zero)
        tracker.linkLost()
        _ = tracker.tick(now: Instant(milliseconds: 35_000))
        // The daemon holds a result for 10 minutes. The query stops 30 s before that time.
        #expect({ tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: Instant(milliseconds: 570_001)) }().send.isEmpty)
        tracker.linkLost()
        #expect({ tracker.linkLive(epoch: "e2", maxAgeMs: 30_000, now: Instant(milliseconds: 100_000)) }().isEmpty)
        #expect(!tracker.isTracking(id: "c1"))
    }

    @Test("a welcome with a new epoch ends each open command as indeterminate")
    func newEpoch() {
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        _ = tracker.submit(Self.command, id: "c1", epoch: "e1", now: .zero)
        tracker.ack(CmdAck(id: "c1", dup: false))
        tracker.linkLost()
        let actions = tracker.linkLive(epoch: "e2", maxAgeMs: 30_000, now: Instant(milliseconds: 500))
        #expect(actions.send.isEmpty)
        #expect(actions.outcomes == [CommandOutcome(id: "c1", status: .indeterminate, code: CommandCode.daemonRestarted)])
    }

    @Test("a command with no link ends as indeterminate in bounded time")
    func noLink() {
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        _ = tracker.submit(Self.command, id: "c1", epoch: "e1", now: .zero)
        tracker.linkLost()
        #expect(tracker.nextDeadline == Instant(milliseconds: 35_000))
        #expect(tracker.tick(now: Instant(milliseconds: 34_999)).isEmpty)
        #expect(tracker.tick(now: Instant(milliseconds: 35_000)).outcomes.map(\.status) == [.indeterminate])
    }

    @Test("the tracker has room for a bounded count of open commands")
    func room() {
        var limits = Limits()
        limits.maxPendingCommands = 2
        var tracker = CommandTracker(limits: limits)
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        _ = tracker.submit(Self.command, id: "c1", epoch: "e1", now: .zero)
        #expect(tracker.hasRoom)
        _ = tracker.submit(Self.command, id: "c2", epoch: "e1", now: .zero)
        #expect(!tracker.hasRoom)
    }
}

@Suite("Commands: at most once (ledger and tracker with seeded faults)")
struct CommandPropertyTests {
    /// The scenario of the specification, section "One session, end to end".
    @Test("the lost reply: the handler runs one time and the client gets ok after the reconnect")
    func lostReply() {
        var store = sampleStore()
        var ledger = CommandLedger()
        var tracker = CommandTracker()
        _ = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: .zero)
        var runs = 0
        let first = tracker.submit(CommandTrackerTests.command, id: "c1", epoch: "e1", now: .zero)
        if case .run = ledger.receive(first, from: "app", store: store, now: Instant(milliseconds: 140)) { runs += 1 }
        _ = store.apply([.delete(EntityKey(kind: "attention", id: "att:1"))])
        // The link drops. The result does not arrive.
        _ = ledger.finish(id: "c1", reply: .ok, head: store.head, now: Instant(milliseconds: 300))
        tracker.linkLost()
        let resend = tracker.linkLive(epoch: "e1", maxAgeMs: 30_000, now: Instant(milliseconds: 20_900))
        #expect(resend.send.first?.ageMs == 20_900)
        var outcome: CommandOutcome?
        for cmd in resend.send {
            switch ledger.receive(cmd, from: "app", store: store, now: Instant(milliseconds: 20_950)) {
            case .run: runs += 1
            case .reply(let messages):
                #expect(messages.first == .cmdAck(CmdAck(id: "c1", dup: true)))
                for case .cmdResult(let result) in messages { outcome = tracker.result(result) }
            }
        }
        #expect(runs == 1)
        #expect(outcome == CommandOutcome(id: "c1", status: .ok, atSeq: 3))
    }

    @Test("random faults: each command runs at most one time and reaches a final state")
    func randomFaults() async {
        await forEachSeed(propertySeeds(500)) { seed in self.randomFaults(seed: seed) }
    }

    /// One seed of `randomFaults`.
    private func randomFaults(seed: Int) {
        var random = SeededRandom(seed: UInt64(seed) &+ 77)
        var store = sampleStore()
        var ledger = CommandLedger()
        var tracker = CommandTracker()
        var now = Instant.zero
        var linkUp = true
        var toDaemon: [Cmd] = []
        var toClient: [ControlMessage] = []
        var runs: [String: Int] = [:]
        var running: [String] = []
        var outcomes: [String: CommandOutcome] = [:]
        var submitted: [String] = []
        var epochNumber = 1
        _ = tracker.linkLive(epoch: store.epoch, maxAgeMs: 30_000, now: now)

        func take(_ actions: CommandTracker.Actions) {
            if linkUp { toDaemon.append(contentsOf: actions.send) }
            for outcome in actions.outcomes { outcomes[outcome.id] = outcome }
        }
        func deliverToDaemon() {
            guard !toDaemon.isEmpty else { return }
            let cmd = toDaemon.removeFirst()
            switch ledger.receive(cmd, from: "app", store: store, now: now) {
            case .reply(let messages): toClient.append(contentsOf: messages)
            case .run(let ack):
                runs[cmd.id, default: 0] += 1
                running.append(cmd.id)
                toClient.append(ack)
            }
        }
        func deliverToClient() {
            guard !toClient.isEmpty else { return }
            switch toClient.removeFirst() {
            case .cmdAck(let ack): tracker.ack(ack)
            case .cmdResult(let result): if let outcome = tracker.result(result) { outcomes[outcome.id] = outcome }
            default: break
            }
        }
        func finishOne(index: Int) {
            let id = running.remove(at: index)
            let reply: CommandReply = random.chance(3, in: 4) ? .ok : .failed(code: "adapter_error")
            if let routed = ledger.finish(id: id, reply: reply, head: store.head, now: now), linkUp {
                toClient.append(.cmdResult(routed.result))
            }
        }
        func advance(_ milliseconds: Int64) {
            now = now + milliseconds
            take(tracker.tick(now: now))
            for routed in ledger.expire(now: now) {
                running.removeAll { $0 == routed.result.id }
                if linkUp { toClient.append(.cmdResult(routed.result)) }
            }
        }

        for _ in 0..<random.next(in: 30...200) {
            switch random.next(in: 0...99) {
            case 0..<18:
                guard linkUp, tracker.hasRoom else { continue }
                let id = "c\(submitted.count)"
                submitted.append(id)
                var command = CommandTrackerTests.command
                if random.chance(1, in: 4) {
                    command.pre = Precondition(key: agentKey("a"), rev: random.chance(1, in: 2) ? 1 : 99)
                }
                toDaemon.append(tracker.submit(command, id: id, epoch: store.epoch, now: now))
            case 18..<40: deliverToDaemon()
            case 40..<62: deliverToClient()
            case 62..<74: if !running.isEmpty { finishOne(index: random.next(in: 0...(running.count - 1))) }
            case 74..<82:
                // The link drops. Each frame in flight is lost.
                linkUp = false
                toDaemon = []
                toClient = []
                tracker.linkLost()
            case 82..<90:
                if !linkUp {
                    linkUp = true
                    take(tracker.linkLive(epoch: store.epoch, maxAgeMs: 30_000, now: now))
                }
            case 90..<93:
                // The daemon restarts: a new epoch, an empty table, no link.
                epochNumber += 1
                store = EntityStore(epoch: "e\(epochNumber)")
                _ = store.apply([.put(agentKey("a"), data: ["n": 1])])
                ledger = CommandLedger()
                running = []
                linkUp = false
                toDaemon = []
                toClient = []
                tracker.linkLost()
            default: advance(Int64(random.next(in: 0...9_000)))
            }
        }
        // The heal phase: no fault, and enough time for each deadline.
        if !linkUp {
            linkUp = true
            take(tracker.linkLive(epoch: store.epoch, maxAgeMs: 30_000, now: now))
        }
        for _ in 0..<80 {
            while !toDaemon.isEmpty { deliverToDaemon() }
            while !running.isEmpty { finishOne(index: 0) }
            while !toClient.isEmpty { deliverToClient() }
            advance(1_000)
        }
        #expect(tracker.pendingCount == 0, "seed \(seed)")
        for id in submitted {
            let count = runs[id, default: 0]
            #expect(count <= 1, "seed \(seed): \(id) ran \(count) times")
            guard let outcome = outcomes[id] else {
                Issue.record("seed \(seed): \(id) has no final state")
                continue
            }
            switch outcome.status {
            case .ok, .failed: #expect(count == 1, "seed \(seed): \(id) is \(outcome.status) and ran \(count) times")
            case .rejected: #expect(count == 0, "seed \(seed): \(id) is rejected and ran \(count) times")
            default: break
            }
        }
    }
}

import OrchCore
import Testing

/// Commands through both sessions, the hub and simulated wires.
@Suite("Commands through the sessions")
struct SessionCommandTests {
    private let seen = Command(action: CommandAction.agentSeen, target: agentKey("auth-fixes"))

    private func live(_ world: SimWorld) {
        world.publish([.put(agentKey("auth-fixes"), data: ["status": "blocked"])])
        world.startAll()
        world.settle()
    }

    @Test("a command runs one time and its result arrives with the seq of its effect")
    func endToEnd() {
        let world = SimWorld()
        live(world)
        var requests: [ServerHub.CommandRequest] = []
        world.commandPolicy = {
            requests.append($0)
            return nil
        }
        let command = Command(
            action: CommandAction.agentAnswer, target: agentKey("auth-fixes"), args: ["text": "yes"],
            pre: Precondition(key: agentKey("auth-fixes"), rev: 1))
        #expect({ world.submit(command, id: "c1") }() == .accepted)
        #expect({ world.submit(command, id: "c1") }() == .invalid("the id is in use"))
        world.settle()
        #expect(requests.count == 1)
        #expect(requests.first?.id == "c1")
        #expect(requests.first?.action == CommandAction.agentAnswer)
        #expect(requests.first?.args == ["text": "yes"])
        #expect(requests.first?.client.instance == "app-0")
        #expect(requests.first?.peer == .unix)
        #expect(world.hub.runningCommandCount == 1)
        #expect(world.clients[0].outcomes.isEmpty)
        // The handler changes the store, then it reports the end.
        world.publish([.put(agentKey("auth-fixes"), data: ["status": "working"])])
        world.finishCommand("c1")
        world.settle()
        #expect(world.clients[0].outcomes == [CommandOutcome(id: "c1", status: .ok, atSeq: 2)])
        #expect(world.clients[0].session.pendingCommandCount == 0)
        #expect(world.hub.runningCommandCount == 0)
        // The delta of the effect arrived before the result.
        #expect(world.isCurrent())
    }

    @Test("a command is possible only in the state live")
    func onlyInLive() {
        let world = SimWorld()
        #expect({ world.submit(seen, id: "c1") }() == .notLive)
        live(world)
        world.clients[0].frozen = true
        world.run(for: 10_000)
        #expect(world.clients[0].state == .stale)
        #expect({ world.submit(seen, id: "c1") }() == .notLive)
        #expect({ world.submit(seen, id: "") }() == .notLive)
        world.clients[0].frozen = false
        world.settle()
        #expect({ world.submit(seen, id: "") }() == .invalid("the id must have 1 to 128 bytes"))
        #expect({ world.submit(seen, id: "c1") }() == .accepted)
        world.settle()
        #expect(world.clients[0].outcomes.map(\.status) == [.ok])
    }

    @Test("the handler runs one time when the result is lost and the client sends the command again")
    func resultLost() {
        let world = SimWorld()
        live(world)
        world.commandPolicy = { _ in nil }
        #expect({ world.submit(seen, id: "c1") }() == .accepted)
        world.settle()
        #expect(world.commandRuns["c1"] == 1)
        // The link is half-open when the result goes out: the result is lost.
        world.clients[0].frozen = true
        world.finishCommand("c1", reply: CommandReply(status: .ok, detail: ["note": "done"]))
        world.settle()
        world.cutLink()
        world.clients[0].frozen = false
        world.run(until: { !world.clients[0].outcomes.isEmpty })
        #expect(world.clients[0].connects == 2)
        #expect(world.commandRuns["c1"] == 1)
        #expect(world.clients[0].outcomes == [CommandOutcome(id: "c1", status: .ok, detail: ["note": "done"], atSeq: 1)])
    }

    @Test("a command that still runs when the client returns runs one time, and the result goes to the new connection")
    func retryWhileRunning() {
        let world = SimWorld()
        live(world)
        world.commandPolicy = { _ in nil }
        #expect({ world.submit(seen, id: "c1") }() == .accepted)
        world.settle()
        world.cutLink()
        world.run(until: { world.clients[0].state == .live })
        world.settle()
        #expect(world.commandRuns["c1"] == 1)
        #expect(world.clients[0].outcomes.isEmpty)
        world.finishCommand("c1")
        world.settle()
        #expect(world.clients[0].outcomes.map(\.status) == [.ok])
        #expect(world.commandRuns["c1"] == 1)
    }

    @Test("a command that the daemon never got runs one time after the reconnect")
    func commandLost() {
        let world = SimWorld()
        live(world)
        // The link is half-open: the command does not arrive.
        world.clients[0].frozen = true
        #expect({ world.submit(seen, id: "c1") }() == .accepted)
        world.run(for: 1_000)
        world.cutLink()
        world.clients[0].frozen = false
        world.run(until: { !world.clients[0].outcomes.isEmpty })
        #expect(world.commandRuns["c1"] == 1)
        #expect(world.clients[0].outcomes.map(\.status) == [.ok])
    }

    @Test("a command that waits longer than 30 s for a link does not run")
    func tooOld() {
        let world = SimWorld()
        live(world)
        world.clients[0].frozen = true
        #expect({ world.submit(seen, id: "c1") }() == .accepted)
        world.run(for: 5_000)
        #expect(world.clients[0].state == .backoff)
        // No daemon for 40 s.
        world.serverMode = .down
        world.clients[0].frozen = false
        world.run(for: 40_000)
        world.serverMode = .up
        world.trigger(.userRetry)
        world.run(for: 10_000)
        #expect(world.commandRuns["c1"] == nil)
        // With no link the command ended as indeterminate. On the new link the daemon said that it holds no record.
        #expect(world.clients[0].outcomes == [
            CommandOutcome(id: "c1", status: .indeterminate, code: CommandCode.noResult),
            CommandOutcome(id: "c1", status: .rejected, code: CommandCode.expired, replacesIndeterminate: true),
        ])
        #expect(world.clients[0].session.pendingCommandCount == 0)
    }

    @Test("after a daemon restart the client does not send an old command again")
    func daemonRestart() {
        let world = SimWorld()
        live(world)
        world.commandPolicy = { _ in nil }
        #expect({ world.submit(seen, id: "c1") }() == .accepted)
        world.settle()
        world.restartServer()
        world.run(until: { world.clients[0].state == .live })
        world.settle()
        #expect(world.commandRuns["c1"] == 1)
        #expect(world.clients[0].outcomes.map(\.status) == [.indeterminate])
        #expect(world.clients[0].outcomes.first?.code == CommandCode.daemonRestarted)
        #expect(world.hub.runningCommandCount == 0)
    }

    @Test("the daemon rejects an old epoch, an age above 30 s and a false precondition, and the handler does not run")
    func ledgerRulesOnTheWire() throws {
        var peer = try RawPeer.open()
        peer.handle(peer.hub.publish([.put(agentKey("auth-fixes"), data: ["status": "blocked"])], now: .zero).effects)
        peer.drain()
        _ = try peer.messages()
        func cmd(_ id: String, epoch: String = "epoch-1", ageMs: Int64 = 0, rev: UInt64? = nil) -> ControlMessage {
            .cmd(
                Cmd(
                    id: id, epoch: epoch, ageMs: ageMs, target: agentKey("auth-fixes"), action: CommandAction.agentApprove,
                    args: .object([:]), pre: rev.map { Precondition(key: agentKey("auth-fixes"), rev: $0) }))
        }
        peer.send(cmd("old-epoch", epoch: "epoch-0"))
        peer.send(cmd("too-old", ageMs: 30_001))
        peer.send(cmd("wrong-rev", rev: 7))
        let results = try peer.messages().compactMap { message -> CmdResult? in
            if case .cmdResult(let result) = message { return result }
            return nil
        }
        #expect(results.map(\.id) == ["old-epoch", "too-old", "wrong-rev"])
        #expect(results.allSatisfy { $0.status == .rejected })
        #expect(results.map(\.code) == [CommandCode.staleEpoch, CommandCode.expired, CommandCode.preconditionFailed])
        let ran = peer.effects.contains {
            if case .runCommand = $0 { return true }
            return false
        }
        #expect(!ran)

        // A command at the age limit with the right rev runs.
        peer.send(cmd("fine", ageMs: 30_000, rev: 1))
        #expect(peer.effects.contains { effect in
            if case .runCommand(let request) = effect { return request.id == "fine" }
            return false
        })
        #expect(try { try peer.messages() }().map(\.type) == ["cmd.ack"])
    }

    @Test("a cmd with no age_ms or a negative age_ms gets error bad_message, and the handler does not run")
    func ageIsRequired() throws {
        var peer = try RawPeer.open()
        let head = #"{"t":"cmd","id":"ID","epoch":"epoch-1","target":{"kind":"agent","id":"auth-fixes"},"action":"agent.seen""#
        func frame(_ id: String, _ age: String) -> [UInt8] {
            Frame(kind: .control, payload: Array((head.replacingOccurrences(of: "ID", with: id) + age + "}").utf8)).encoded()
        }
        peer.send(frame("no-age", ""))
        peer.send(frame("null-age", #","age_ms":null"#))
        peer.send(frame("negative", #","age_ms":-9000000000000000"#))
        peer.send(frame("minus-one", #","age_ms":-1"#))
        #expect(!peer.closed)
        let messages = try peer.messages()
        #expect(messages.count == 4)
        for message in messages {
            guard case .error(let error) = message else {
                Issue.record("not an error message: \(message)")
                continue
            }
            #expect(error.code == .badMessage)
            #expect(error.msg.contains("age_ms"))
        }
        let ran = peer.effects.contains {
            if case .runCommand = $0 { return true }
            return false
        }
        #expect(!ran)

        peer.send(frame("zero", #","age_ms":0"#))
        #expect(try { try peer.messages() }().map(\.type) == ["cmd.ack"])
    }

    @Test("the hub rejects an unknown action with unknown_action, and a command above the limit of the client with too_many_running")
    func hubCommandLimits() throws {
        var peer = try RawPeer.open()
        func cmd(_ id: String, action: String = CommandAction.agentSeen) -> ControlMessage {
            .cmd(Cmd(id: id, epoch: "epoch-1", ageMs: 0, target: agentKey("auth-fixes"), action: action))
        }
        func requests() -> [String] {
            peer.effects.compactMap { effect in
                if case .runCommand(let request) = effect { return request.id }
                return nil
            }
        }
        peer.send(cmd("shell", action: "shell.exec"))
        #expect(requests().isEmpty)
        #expect(try peer.messages() == [.cmdResult(CmdResult(id: "shell", status: .rejected, code: CommandCode.unknownAction))])

        let limit = Limits.standard.maxRunningCommandsPerClient
        for index in 0...limit { peer.send(cmd("c\(index)")) }
        #expect(requests().count == limit)
        #expect(peer.hub.runningCommandCount == limit)
        let results = try peer.messages().compactMap { message -> CmdResult? in
            if case .cmdResult(let result) = message { return result }
            return nil
        }
        #expect(results == [CmdResult(id: "c\(limit)", status: .rejected, code: CommandCode.tooManyRunning)])
    }

    @Test("a handler that never ends gets the action timeout, and the client gets failed with timeout")
    func actionTimeout() {
        let world = SimWorld()
        live(world)
        world.commandPolicy = { _ in nil }
        #expect({ world.submit(seen, id: "c1") }() == .accepted)
        world.run(for: 24_999)
        #expect(world.clients[0].outcomes.isEmpty)
        world.run(for: 1)
        // A timeout has no known effect, so the result has no at_seq.
        #expect(world.clients[0].outcomes == [CommandOutcome(id: "c1", status: .failed, code: CommandCode.timeout)])
        // A late end of the handler changes nothing.
        world.finishCommand("c1")
        world.settle()
        #expect(world.clients[0].outcomes.count == 1)
    }

    @Test("the result of a command goes only to the client that sent it")
    func resultRouting() {
        let world = SimWorld(clients: 3)
        live(world)
        #expect({ world.submit(seen, id: "c1", 1) }() == .accepted)
        world.settle()
        #expect(world.clients[1].outcomes.map(\.id) == ["c1"])
        #expect(world.clients[0].outcomes.isEmpty)
        #expect(world.clients[2].outcomes.isEmpty)
    }

    /// Random commands, random handler ends and random link faults for one seed.
    /// Returns the world after the faults stopped, and the ids that `submit` accepted.
    private func faultScenario(seed: Int) -> (world: SimWorld, accepted: [String]) {
        let world = SimWorld(seed: UInt64(seed) &* 104_729 &+ 3, clients: 2)
        var random = SeededRandom(seed: UInt64(seed))
        var policy = SeededRandom(seed: UInt64(seed) ^ 0xC0FFEE)
        world.plans = { random in
            (FaultPlan.random(seed: random.next(), maxOffset: 3_000), FaultPlan.random(seed: random.next(), maxOffset: 3_000))
        }
        // The handler ends at once, ends later, or never ends.
        world.commandPolicy = { _ in policy.chance(1, in: 2) ? .ok : nil }
        world.publish([.put(agentKey("auth-fixes"), data: ["status": "blocked"])])
        world.startAll()
        var accepted: [String] = []
        var counter = 0
        for _ in 0..<80 {
            switch random.next(in: 0...9) {
            case 0, 1, 2, 3:
                let client = random.next(in: 0...1)
                counter += 1
                let id = "c\(counter)"
                if world.submit(seen, id: id, client) == .accepted { accepted.append(id) }
            case 4, 5:
                if let id = world.runningCommands.first, random.chance(2, in: 3) {
                    world.finishCommand(id, reply: random.chance(3, in: 4) ? .ok : .failed(code: "no_agent"))
                }
            case 6:
                world.cutLink(random.next(in: 0...1))
            default:
                break
            }
            world.run(for: Int64(random.next(in: 0...2_500)))
        }
        // The faults stop. Each command must get a final state: the longest wait is the action timeout of 25 s,
        // then the query of the client at 30 s and its answer time of 5 s.
        world.plans = { _ in (.none, .none) }
        world.cutLink(0)
        world.cutLink(1)
        world.run(for: 120_000)
        return (world, accepted)
    }

    /// F6 as a property. A failure names its seed.
    @Test("with random link faults a handler never runs two times, and each command gets a final state")
    func commandProperty() async {
        await forEachSeed(propertySeeds(300)) { seed in self.commandProperty(seed: seed) }
    }

    /// One seed of `commandProperty`.
    private func commandProperty(seed: Int) {
        let (world, accepted) = faultScenario(seed: seed)
        for (id, runs) in world.commandRuns {
            #expect(runs == 1, "seed \(seed): the handler ran \(runs) times for \(id)")
        }
        let outcomes = world.clients.flatMap(\.outcomes)
        for id in accepted {
            let mine = outcomes.filter { $0.id == id }
            guard let last = mine.last else {
                Issue.record("seed \(seed): no outcome for \(id)")
                continue
            }
            // One outcome, or an indeterminate one and then the real one.
            let legal = mine.count == 1 || (mine.count == 2 && mine[0].status == .indeterminate && last.replacesIndeterminate)
            #expect(legal, "seed \(seed): \(mine)")
            switch last.status {
            case .ok, .failed: #expect(world.commandRuns[id] == 1, "seed \(seed): \(id) is \(last.status) and did not run")
            case .rejected: #expect(world.commandRuns[id] == nil, "seed \(seed): \(id) was rejected and ran")
            case .indeterminate, .unrecognized:
                // The daemon did not restart, so the client can always learn the real end.
                Issue.record("seed \(seed): \(id) ended as \(last.status)")
            }
        }
        #expect(world.clients.allSatisfy { $0.session.pendingCommandCount == 0 }, "seed \(seed)")
    }

    @Test("the fault scenario of the command property test meets each kind of end")
    func commandPropertyCoverage() {
        var accepted = 0
        var runs = 0
        var statuses: [String: Int] = [:]
        var dials = 0
        for seed in 0..<60 {
            let result = faultScenario(seed: seed)
            accepted += result.accepted.count
            runs += result.world.commandRuns.count
            dials += result.world.clients.reduce(0) { $0 + $1.connects }
            for outcome in result.world.clients.flatMap(\.outcomes) {
                statuses["\(outcome.status.wireValue)/\(outcome.code ?? "-")", default: 0] += 1
            }
        }
        print("command property coverage, 60 seeds: accepted \(accepted), ran \(runs), dials \(dials), outcomes \(statuses.sorted { $0.key < $1.key })")
        #expect(accepted > 300)
        #expect(runs > 200)
        #expect(statuses["ok/-", default: 0] > 100)
        #expect(statuses["failed/timeout", default: 0] > 10)
        #expect(statuses["failed/no_agent", default: 0] > 0)
        // At least one command was indeterminate for a time, and then got its real end.
        #expect(statuses.keys.contains { $0.hasPrefix("indeterminate/") })
    }
}

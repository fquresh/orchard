import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

@Suite("command router: approve, deny, answer")
struct DecisionTests {
    @Test("approve answers the held hook, and the audit line holds who, the tool and the digest of the input")
    func approveHeld() async throws {
        let rig = RouterRig()
        let ticket = try rig.hold()
        let reply = await rig.router.handle(agentCall("agent.approve", args: ["request": .string(ticket.id)], peer: tailnetPeer))
        #expect(reply == .ok)
        #expect(await ticket.outcome() == .decided(.allow(updatedInput: nil)))
        let line = try #require(try rig.auditLines().first)
        #expect(line["action"]?.stringValue == "agent.approve")
        #expect(line["agent"]?.stringValue == "cc:s1")
        #expect(line["tool"]?.stringValue == "Bash")
        #expect(line["request"]?.stringValue == ticket.id)
        #expect(line["path"]?.stringValue == "hook")
        #expect(line["status"]?.stringValue == "ok")
        #expect(line["who"]?["client"]?.stringValue == "orch-app")
        #expect(line["who"]?["peer"]?.stringValue == "tailnet:node-9")
        #expect(line["input_digest"]?.stringValue == AuditRecord.digest(of: ["command": "ls -la"]))
        #expect(!(try String(contentsOfFile: rig.auditPath, encoding: .utf8)).contains("ls -la"), "the log holds no tool input")
    }

    @Test("approve without a request id answers the oldest request of the agent")
    func approveOldest() async throws {
        let rig = RouterRig()
        let first = try rig.hold(tool: "Bash")
        rig.clock.advance(ms: 10)
        let second = try rig.hold(tool: "Edit")
        #expect(await rig.router.handle(agentCall("agent.approve")) == .ok)
        #expect(await first.outcome() == .decided(.allow(updatedInput: nil)))
        #expect(rig.broker.open.map(\.id) == [second.id])
    }

    @Test("deny sends the message and the interrupt flag, and a default message when none is given")
    func denyHeld() async throws {
        let rig = RouterRig()
        let ticket = try rig.hold()
        let reply = await rig.router.handle(agentCall("agent.deny", args: ["message": "use the test db", "interrupt": true]))
        #expect(reply == .ok)
        #expect(await ticket.outcome() == .decided(.deny(message: "use the test db", interrupt: true)))
        let second = try rig.hold()
        _ = await rig.router.handle(agentCall("agent.deny"))
        #expect(await second.outcome() == .decided(.deny(message: "Denied from the orchestration app", interrupt: false)))
    }

    @Test("answer puts the answers into the updated input of an allow, and keeps the questions")
    func answerQuestion() async throws {
        let rig = RouterRig()
        let input = #"{"questions":[{"question":"Which database?","options":[{"label":"sqlite"},{"label":"postgres"}]}]}"#
        let ticket = try rig.hold(tool: "AskUserQuestion", input: input)
        let reply = await rig.router.handle(agentCall("agent.answer", args: ["answers": ["Which database?": "sqlite"]]))
        #expect(reply == .ok)
        guard case .decided(.allow(let updated?)) = await ticket.outcome() else {
            Issue.record("no allow with an updated input")
            return
        }
        #expect(updated["answers"]?["Which database?"]?.stringValue == "sqlite")
        #expect(updated["questions"]?[0]?["question"]?.stringValue == "Which database?")
    }

    @Test("a question refuses a plain approve, and a permission refuses an answer, and bad answers are refused")
    func wrongKind() async throws {
        let rig = RouterRig()
        let question = try rig.hold(session: "s1", tool: "AskUserQuestion", input: #"{"questions":[]}"#)
        let approve = await rig.router.handle(agentCall("agent.approve"))
        #expect(approve.status == .rejected)
        #expect(approve.code == CommandCode.badArgs)
        for bad: JSONValue in [[:], ["answers": [:]], ["answers": ["q": 5]], ["answers": "x"]] {
            let reply = await rig.router.handle(agentCall("agent.answer", args: bad))
            #expect(reply.code == CommandCode.badArgs)
        }
        #expect(rig.broker.open.map(\.id) == [question.id], "a refused command leaves the request open")
        let permission = try rig.hold(session: "s2")
        let answer = await rig.router.handle(agentCall("agent.answer", "cc:s2", args: ["answers": ["q": "a"]]))
        #expect(answer.code == CommandCode.badArgs)
        #expect(rig.broker.request(id: permission.id) != nil)
    }

    @Test("a request of another agent, a closed request and a second approve are rejected")
    func requestGone() async throws {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent(state: .working))
        let ticket = try rig.hold(session: "s1")
        let other = await rig.router.handle(agentCall("agent.approve", "cc:s2", args: ["request": .string(ticket.id)]))
        #expect(other.status == .rejected)
        #expect(other.code == "no_pending_request")
        #expect(await rig.router.handle(agentCall("agent.approve")) == .ok)
        let again = await rig.router.handle(agentCall("agent.approve"))
        #expect(again.status == .rejected)
        #expect(again.code == "no_pending_request")
        let lines = try rig.auditLines()
        #expect(lines.map { $0["status"]?.stringValue } == ["rejected", "ok", "rejected"], "each try has an audit line")
    }

    @Test("a command for a request that timed out is rejected and sends no key")
    func afterTimeout() async throws {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent())
        let ticket = try rig.hold()
        rig.clock.advance(ms: PermissionBroker.defaultTimeoutMs)
        rig.broker.expire()
        #expect(await ticket.outcome() == .timedOut)
        // The agent still waits in the terminal and has a herdr pane: the keys path answers it.
        let reply = await rig.router.handle(agentCall("agent.approve"))
        #expect(reply == .ok)
        #expect(rig.herdr.calls == [.keys(["enter"], PaneAddress(session: "main", pane: "w1:p1")!)])
    }

    @Test("a second click right after a hook decision sends no key to the pane")
    func doubleClick() async throws {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent())
        _ = try rig.hold()
        #expect(await rig.router.handle(agentCall("agent.approve")) == .ok)
        let second = await rig.router.handle(agentCall("agent.approve"))
        #expect(second.status == .rejected)
        #expect(second.code == "no_pending_request")
        #expect(rig.herdr.calls.isEmpty)
        // After the memory time the keys path is open again.
        rig.clock.advance(ms: 5_001)
        #expect(await rig.router.handle(agentCall("agent.approve")) == .ok)
        #expect(rig.herdr.calls.count == 1)
    }
}

@Suite("command router: herdr fallback")
struct FallbackTests {
    private let pane = PaneAddress(session: "main", pane: "w1:p1")!

    @Test("approve sends enter, deny sends esc, and an answer sends down keys and enter")
    func keys() async {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent())
        #expect(await rig.router.handle(agentCall("agent.approve")) == .ok)
        #expect(await rig.router.handle(agentCall("agent.deny")) == .ok)
        #expect(await rig.router.handle(agentCall("agent.answer", args: ["option": 2])) == .ok)
        #expect(rig.herdr.calls == [.keys(["enter"], pane), .keys(["esc"], pane), .keys(["down", "down", "enter"], pane)])
    }

    @Test("a menu answer needs an option from 0 to 9")
    func badOption() async {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent())
        for args: JSONValue in [[:], ["option": 10], ["option": -1], ["option": "x"]] {
            #expect(await rig.router.handle(agentCall("agent.answer", args: args)).code == CommandCode.badArgs)
        }
        #expect(rig.herdr.calls.isEmpty)
    }

    @Test("no key goes out when the agent does not wait, has no pane, or herdr is missing")
    func noPath() async {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:working", waitingAgent(state: .working))
        rig.lookup.set(agent: "cc:nopane", waitingAgent(pane: nil))
        rig.lookup.set(agent: "cc:badpane", waitingAgent(pane: "--evil"))
        #expect(await rig.router.handle(agentCall("agent.approve", "cc:working")).code == "no_pending_request")
        #expect(await rig.router.handle(agentCall("agent.approve", "cc:nopane")).code == "no_control_path")
        #expect(await rig.router.handle(agentCall("agent.approve", "cc:badpane")).code == "no_control_path")
        #expect(await rig.router.handle(agentCall("agent.approve", "cc:missing")).code == CommandCode.unknownTarget)
        #expect(rig.herdr.calls.isEmpty)
        let bare = RouterRig(withHerdr: false)
        bare.lookup.set(agent: "cc:s1", waitingAgent())
        #expect(await bare.router.handle(agentCall("agent.approve")).code == "no_control_path")
    }

    @Test("a failed herdr call gives failed with a code and no herdr text")
    func herdrFails() async {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent())
        rig.herdr.result = .failed("herdr exited with code 3")
        let reply = await rig.router.handle(agentCall("agent.approve"))
        #expect(reply.status == .failed)
        #expect(reply.code == "herdr_failed")
    }

    @Test("prompt goes to herdr agent prompt, and the audit line holds the digest and not the text")
    func prompt() async throws {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent(state: .ready))
        let text = "run the tests\nthen fix the failures"
        #expect(await rig.router.handle(agentCall("agent.prompt", args: ["text": .string(text)])) == .ok)
        #expect(rig.herdr.calls == [.prompt(text, pane)])
        let line = try #require(try rig.auditLines().first)
        #expect(line["input_digest"]?.stringValue == AuditRecord.digest(of: text))
        #expect(!(try String(contentsOfFile: rig.auditPath, encoding: .utf8)).contains("run the tests"))
    }

    @Test("a prompt with no text, a text above 16 KiB, a NUL byte or no pane is refused")
    func promptRefused() async {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent())
        rig.lookup.set(agent: "cc:nopane", waitingAgent(pane: nil))
        for args: JSONValue in [[:], ["text": ""], ["text": .string(String(repeating: "a", count: 16_385))], ["text": "a\u{0}b"], ["text": 5]] {
            #expect(await rig.router.handle(agentCall("agent.prompt", args: args)).code == CommandCode.badArgs)
        }
        #expect(await rig.router.handle(agentCall("agent.prompt", "cc:nopane", args: ["text": "hi"])).code == "no_control_path")
        #expect(rig.herdr.calls.isEmpty)
    }

    @Test("interrupt sends esc to the pane")
    func interrupt() async {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent(state: .working))
        #expect(await rig.router.handle(agentCall("agent.interrupt")) == .ok)
        #expect(rig.herdr.calls == [.keys(["esc"], pane)])
        rig.lookup.set(agent: "cc:nopane", waitingAgent(pane: nil))
        #expect(await rig.router.handle(agentCall("agent.interrupt", "cc:nopane")).code == "no_control_path")
    }
}

@Suite("command router: terminate")
struct TerminateTests {
    private func rig() -> RouterRig {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent(state: .working))
        rig.table.set(pid: 4242, startMs: 111)
        return rig
    }

    @Test("the process ends after /exit: no signal goes out")
    func exitEnds() async {
        let rig = rig()
        let table = rig.table
        rig.herdr.onCall = { _ in table.remove(pid: 4242) }
        let reply = await rig.router.handle(agentCall("agent.terminate"))
        #expect(reply.status == .ok)
        #expect(reply.detail?["how"]?.stringValue == "exit")
        #expect(rig.signals.sent.isEmpty)
        #expect(rig.herdr.calls == [.run("/exit", PaneAddress(session: "main", pane: "w1:p1")!)])
    }

    @Test("the process that ignores /exit gets SIGTERM after 3 s and ends")
    func termEnds() async {
        let rig = rig()
        let table = rig.table
        rig.signals.onSend = { signal, pid in if signal == SIGTERM { table.remove(pid: pid) } }
        let reply = await rig.router.handle(agentCall("agent.terminate"))
        #expect(reply.detail?["how"]?.stringValue == "term")
        #expect(rig.signals.sent == [SIGTERM])
        #expect(rig.timer.elapsedMs == 3_000)
    }

    @Test("the process that ignores SIGTERM gets SIGKILL after 5 s")
    func killEnds() async {
        let rig = rig()
        let table = rig.table
        let termAt = Locked<Int64>(0)
        let timer = rig.timer
        rig.signals.onSend = { signal, pid in
            if signal == SIGTERM { termAt.value = timer.elapsedMs }
            if signal == SIGKILL {
                #expect(timer.elapsedMs - termAt.value == 5_000, "SIGKILL comes 5 s after SIGTERM")
                table.remove(pid: pid)
            }
        }
        let reply = await rig.router.handle(agentCall("agent.terminate"))
        #expect(reply.status == .ok)
        #expect(reply.detail?["how"]?.stringValue == "kill")
        #expect(rig.signals.sent == [SIGTERM, SIGKILL])
        #expect(rig.signals.pids == [4242, 4242])
    }

    @Test("a process that survives SIGKILL gives failed")
    func survives() async {
        let rig = rig()
        let reply = await rig.router.handle(agentCall("agent.terminate"))
        #expect(reply.status == .failed)
        #expect(reply.code == "terminate_failed")
        #expect(rig.signals.sent == [SIGTERM, SIGKILL])
        #expect(rig.timer.elapsedMs < 25_000, "the run ends before the action timeout of the protocol")
    }

    @Test("without a herdr pane the sequence starts with SIGTERM")
    func noPane() async {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent(pane: nil, state: .working))
        rig.table.set(pid: 4242, startMs: 111)
        let table = rig.table
        rig.signals.onSend = { _, pid in table.remove(pid: pid) }
        #expect(await rig.router.handle(agentCall("agent.terminate")).detail?["how"]?.stringValue == "term")
        #expect(rig.herdr.calls.isEmpty)
    }

    @Test("a pid that now names another process gets no signal")
    func pidReused() async {
        let rig = rig()
        let table = rig.table
        // After /exit the old process is gone and a new process has the same pid.
        rig.herdr.onCall = { _ in table.set(pid: 4242, startMs: 999) }
        let reply = await rig.router.handle(agentCall("agent.terminate"))
        #expect(reply.status == .ok)
        #expect(rig.signals.sent.isEmpty)
    }

    @Test("a pid that does not run, no pid and no pane, and a protected pid are refused")
    func refusals() async {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:gone", waitingAgent(pane: nil, pid: 5555))
        rig.lookup.set(agent: "cc:none", waitingAgent(pane: nil, pid: nil))
        rig.lookup.set(agent: "cc:init", waitingAgent(pane: nil, pid: 1))
        rig.table.set(pid: 1, startMs: 1)
        #expect(await rig.router.handle(agentCall("agent.terminate", "cc:gone")).code == "not_running")
        #expect(await rig.router.handle(agentCall("agent.terminate", "cc:none")).code == "no_control_path")
        #expect(await rig.router.handle(agentCall("agent.terminate", "cc:init")).status == .failed)
        #expect(rig.signals.sent.isEmpty)
    }

    @Test("a pane with no pid ends with the exit line and says so")
    func paneOnly() async {
        let rig = RouterRig()
        rig.lookup.set(agent: "cc:s1", waitingAgent(pid: nil, state: .working))
        let reply = await rig.router.handle(agentCall("agent.terminate"))
        #expect(reply.status == .ok)
        #expect(reply.detail?["how"]?.stringValue == "exit_sent")
        #expect(rig.signals.sent.isEmpty)
    }
}

@Suite("command router: other actions")
struct OtherActionTests {
    @Test("an unknown action and an action with no handler are rejected with a reason")
    func unknown() async {
        let rig = RouterRig()
        let unknown = await rig.router.handle(agentCall("agent.dance"))
        #expect(unknown.status == .rejected)
        #expect(unknown.code == CommandCode.unknownAction)
        #expect(unknown.detail?["reason"]?.stringValue?.isEmpty == false)
        let snooze = await rig.router.handle(agentCall("agent.snooze"))
        #expect(snooze.status == .rejected)
        #expect(snooze.code == "unsupported")
        #expect(snooze.detail?["reason"]?.stringValue?.contains("agent.snooze") == true)
    }

    @Test("a target that is not an agent is rejected for each agent action")
    func badTarget() async {
        let rig = RouterRig()
        let call = ControlCall(client: testClient, peer: .unix, target: EntityKey(kind: EntityKind.worktree, id: "/w"), action: "agent.approve")
        #expect(await rig.router.handle(call).code == "bad_target")
        let none = ControlCall(client: testClient, peer: .unix, target: nil, action: "agent.interrupt")
        #expect(await rig.router.handle(none).code == "bad_target")
    }

    @Test("a handler that another part owns runs before the router, for example agent.seen")
    func extraHandler() async {
        let rig = RouterRig()
        let seen = Locked<[String]>([])
        let router = CommandRouter(
            broker: rig.broker, lookup: rig.lookup, herdr: rig.herdr, processTable: rig.table, signals: rig.signals, timer: rig.timer,
            diff: nil, audit: nil, clock: rig.clock,
            handlers: [CommandAction.agentSeen: { call in
                seen.value.append(call.target?.id ?? "")
                return .ok
            }])
        #expect(await router.handle(agentCall("agent.seen")) == .ok)
        #expect(seen.value == ["cc:s1"])
    }
}

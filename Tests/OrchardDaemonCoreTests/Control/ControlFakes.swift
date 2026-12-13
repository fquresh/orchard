import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

/// A herdr that records each call and answers with a scripted result. No test calls a real herdr.
final class FakeHerdr: HerdrControl, @unchecked Sendable {
    enum Call: Equatable {
        case keys([String], PaneAddress)
        case run(String, PaneAddress)
        case prompt(String, PaneAddress)
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var result: HerdrResult = .done
    /// Runs after each call. A test uses it to end a fake process after `/exit`.
    var onCall: (@Sendable (Call) -> Void)?

    var calls: [Call] { lock.withLock { recorded } }

    private func note(_ call: Call) -> HerdrResult {
        lock.withLock { recorded.append(call) }
        onCall?(call)
        return result
    }

    func sendKeys(_ keys: [String], to pane: PaneAddress) async -> HerdrResult { note(.keys(keys, pane)) }
    func run(line: String, in pane: PaneAddress) async -> HerdrResult { note(.run(line, pane)) }
    func prompt(_ text: String, to pane: PaneAddress) async -> HerdrResult { note(.prompt(text, pane)) }
}

/// A signaler that records each signal. A test decides what a signal does to the fake process table.
final class FakeSignaler: ProcessSignaler, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(signal: Int32, pid: Int32)] = []
    var onSend: (@Sendable (Int32, Int32) -> Void)?

    var sent: [Int32] { lock.withLock { recorded.map(\.signal) } }
    var pids: [Int32] { lock.withLock { recorded.map(\.pid) } }

    func send(_ signal: Int32, to pid: Int32) -> Bool {
        lock.withLock { recorded.append((signal, pid)) }
        onSend?(signal, pid)
        return true
    }
}

/// A timer that never sleeps. It moves the fake clock and tells the test how long the code waited.
final class FakeTimer: ControlTimer, @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0
    private let clock: FakeClock
    /// Runs with the total time after each sleep. A test uses it to end a fake process at a time.
    var onSleep: (@Sendable (Int64) -> Void)?

    init(clock: FakeClock) { self.clock = clock }

    var elapsedMs: Int64 { lock.withLock { total } }

    func sleep(ms: Int64) async {
        let now = lock.withLock { () -> Int64 in
            total += ms
            return total
        }
        clock.advance(ms: ms)
        onSleep?(now)
    }
}

/// Entities by `id`.
final class FakeLookup: EntityLookup, @unchecked Sendable {
    private let lock = NSLock()
    private var agents: [String: AgentRecord] = [:]
    private var worktrees: [String: WorktreeRecord] = [:]

    func set(agent id: String, _ record: AgentRecord) { lock.withLock { agents[id] = record } }
    func set(worktree id: String, _ record: WorktreeRecord) { lock.withLock { worktrees[id] = record } }
    func agent(id: String) async -> AgentRecord? { lock.withLock { agents[id] } }
    func worktree(id: String) async -> WorktreeRecord? { lock.withLock { worktrees[id] } }
}

let testClient = ClientInfo(name: "orch-app", version: "0.1", instance: "inst-1")
let tailnetPeer = PeerInfo(node: "node-9", via: .tailnet)

/// A call for an agent.
func agentCall(_ action: String, _ id: String = "cc:s1", args: JSONValue = .object([:]), peer: PeerInfo = .unix) -> ControlCall {
    ControlCall(client: testClient, peer: peer, target: EntityKey(kind: EntityKind.agent, id: id), action: action, args: args)
}

/// An agent record that waits in a herdr pane.
func waitingAgent(pane: String? = "w1:p1", session: String? = "main", pid: Int64? = 4242, state: AgentState = .needsInput) -> AgentRecord {
    AgentRecord(
        title: "api-tests", harness: "claude-code", cwd: "/work/api-tests", state: state, substate: .permission, pid: pid,
        locator: pane.map { AgentLocator(session: session, pane: $0) })
}

/// The parts of one router test, all fake.
struct RouterRig {
    let clock = FakeClock()
    let dir = TempDir("router")
    let broker: PermissionBroker
    let lookup = FakeLookup()
    let herdr = FakeHerdr()
    let signals = FakeSignaler()
    let table = FakeProcessTable()
    let timer: FakeTimer
    let runner = FakeProcessRunner()
    let audit: AuditLog
    let router: CommandRouter

    var auditPath: String { dir.sub("audit.jsonl") }

    init(withHerdr: Bool = true) {
        broker = PermissionBroker(clock: clock)
        timer = FakeTimer(clock: clock)
        audit = AuditLog(path: dir.sub("audit.jsonl"))
        router = CommandRouter(
            broker: broker, lookup: lookup, herdr: withHerdr ? herdr : nil, processTable: table, signals: signals, timer: timer,
            diff: WorktreeDiff(gitPath: "/usr/bin/git", environment: [:], runner: runner), audit: audit, clock: clock)
    }

    /// The lines of the audit log.
    func auditLines() throws -> [JSONValue] {
        guard let text = try? String(contentsOfFile: auditPath, encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").map { try JSONValue.parse(String($0)) }
    }

    /// Holds a request and returns its ticket.
    func hold(session: String = "s1", tool: String = "Bash", input: String = #"{"command":"ls -la"}"#) throws -> PermissionBroker.Ticket {
        try #require(broker.hold(try HookEvent.parse(permissionPayload(session: session, tool: tool, input: input)).get()))
    }
}

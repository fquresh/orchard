import Foundation
import OrchCore
import OrchardDaemonCore
import OrchTransport
import Testing

/// The whole path on one machine with fakes for the outside: the real `orch-hook` binary, the runtime of the daemon
/// on a unix socket, and a `DaemonClient` as the app. No model runs, and no real herdr or Claude session is touched.
@Suite("control end to end")
struct ControlEndToEndTests {
    private static let session = "0a1b2c3d-1111-4222-8333-444455556666"
    private static let hookBudgetMs: Int64 = 1_000

    private func binary() -> String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/orch-hook").path
    }

    private func start(home: DaemonHome, fixture: ClaudeFixture, log: DaemonLog) async throws -> DaemonRuntime {
        var config = DaemonConfig.defaults(userHome: "/home/dev")
        config.claudeHome = fixture.home
        config.claudeAgentsCommand = false
        let options = RuntimeOptions(
            home: home, config: config, machine: DaemonEngine.MachineFacts(id: "machine-1", host: "test-host", os: "macOS 26.0.0"),
            childEnvironment: [:], timing: testTiming())
        return try await DaemonRuntime.start(
            options: options, parts: DaemonParts(runner: fixture.runner, processTable: fixture.processes, clock: fixture.clock),
            log: log)
    }

    private func hook(_ socket: String, payload: [UInt8]) throws -> (process: Process, stdout: Pipe) {
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: binary())
        process.arguments = ["--hold", "--socket", socket]
        process.environment = [:]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        stdin.fileHandleForWriting.write(Data(payload))
        try stdin.fileHandleForWriting.close()
        return (process, stdout)
    }

    @Test("a PermissionRequest shows as Needs you in under 1 s, the app approves it, and the hook prints the allow reply")
    func approveFromTheApp() async throws {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: Self.session, status: "busy", name: "auth-fixes")
        let short = ShortHome()
        let home = DaemonHome(path: short.path + "/h")
        try home.prepare()
        let log = DaemonLog(path: home.logPath, maxBytes: 1_048_576, level: .debug, echo: false, clock: fixture.clock)
        let runtime = try await start(home: home, fixture: fixture, log: log)
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: home.socketPath)),
            client: ClientInfo(name: "orch-app", version: "0", instance: "e2e-app"), timing: testTiming())
        await client.start()
        let agentID = "cc:" + Self.session
        let working = await waitForReplica(client, withinMs: 5_000) { batch in
            batch.replica.records(AgentRecord.self).first { $0.id == agentID }?.record.state == .working
        }
        #expect(working != nil, "no working agent before the request")

        // Claude Code runs the hook: the real client binary sends the payload and waits.
        let reader = await client.replicaBatches()
        let started = ContinuousClock.now
        let payload = permissionPayload(session: Self.session, tool: "Bash", input: #"{"command":"swift test"}"#, cwd: "/home/dev/api-tests")
        let run = try hook(home.hookSocketPath, payload: payload)
        let needs = await waitForReplica(client, reader: reader, withinMs: 3_000) { batch in
            batch.replica.records(AgentRecord.self).first { $0.id == agentID }?.record.state == .needsInput
        }
        let elapsed = ContinuousClock.now - started
        let record = needs?.replica.records(AgentRecord.self).first { $0.id == agentID }
        #expect(record?.record.state == .needsInput, "the agent did not reach Needs you")
        #expect(record?.record.substate == .permission)
        #expect(record?.record.confidence == .high)
        #expect(elapsed < .milliseconds(Self.hookBudgetMs), "Needs you took \(elapsed)")
        #expect(run.process.isRunning, "the hook must wait for the decision")

        // The app approves, with the precondition of the rev that it saw.
        let key = EntityKey(kind: EntityKind.agent, id: agentID)
        let outcome = try await client.send(
            Command(action: CommandAction.agentApprove, target: key, pre: record.map { Precondition(key: key, rev: $0.rev) }))
        #expect(outcome.status == .ok, "approve gave \(outcome.status) \(outcome.code ?? "")")
        let ended = await waitUntil { !run.process.isRunning }
        #expect(ended, "the hook did not end after the approval")
        let reply = try JSONValue.parse(run.stdout.fileHandleForReading.readDataToEndOfFile().map { $0 })
        #expect(reply["hookSpecificOutput"]?["decision"]?["behavior"]?.stringValue == "allow")

        // The agent leaves Needs you, and the audit log holds one line for the decision.
        let back = await waitForReplica(client, withinMs: 3_000) { batch in
            batch.replica.records(AgentRecord.self).first { $0.id == agentID }?.record.state == .working
        }
        #expect(back != nil, "the agent stayed in Needs you")
        let audit = try String(contentsOfFile: home.auditPath, encoding: .utf8).split(separator: "\n")
        #expect(audit.count == 1)
        let line = try JSONValue.parse(String(audit[0]))
        #expect(line["action"]?.stringValue == "agent.approve")
        #expect(line["tool"]?.stringValue == "Bash")
        #expect(line["agent"]?.stringValue == agentID)
        #expect(line["who"]?["client"]?.stringValue == "orch-app")
        #expect(line["status"]?.stringValue == "ok")
        var info = stat()
        #expect(stat(home.auditPath, &info) == 0 && info.st_mode & 0o777 == 0o600)

        await client.stop()
        await runtime.stop()
        #expect(FileIO.status(home.hookSocketPath) == nil, "stop must remove the hook socket")
    }

    @Test("deny from the app reaches the hook as a deny reply")
    func denyFromTheApp() async throws {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: Self.session, status: "busy", name: "auth-fixes")
        let short = ShortHome()
        let home = DaemonHome(path: short.path + "/h")
        try home.prepare()
        let log = DaemonLog(path: home.logPath, maxBytes: 1_048_576, level: .debug, echo: false, clock: fixture.clock)
        let runtime = try await start(home: home, fixture: fixture, log: log)
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: home.socketPath)),
            client: ClientInfo(name: "orch-app", version: "0", instance: "e2e-app"), timing: testTiming())
        await client.start()
        let agentID = "cc:" + Self.session
        let run = try hook(home.hookSocketPath, payload: permissionPayload(session: Self.session))
        let needs = await waitForReplica(client, withinMs: 5_000) { batch in
            batch.replica.records(AgentRecord.self).first { $0.id == agentID }?.record.state == .needsInput
        }
        #expect(needs != nil)
        let outcome = try await client.send(
            Command(
                action: CommandAction.agentDeny, target: EntityKey(kind: EntityKind.agent, id: agentID),
                args: ["message": "use the test database"]))
        #expect(outcome.status == .ok)
        #expect(await waitUntil { !run.process.isRunning })
        let reply = try JSONValue.parse(run.stdout.fileHandleForReading.readDataToEndOfFile().map { $0 })
        #expect(reply["hookSpecificOutput"]?["decision"]?["behavior"]?.stringValue == "deny")
        #expect(reply["hookSpecificOutput"]?["decision"]?["message"]?.stringValue == "use the test database")
        await client.stop()
        await runtime.stop()
    }

    @Test("the machine entity lists the hook adapter, and a hook socket that cannot open gives a down adapter and a working daemon")
    func hookSocketFault() async throws {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: Self.session, status: "busy", name: "auth-fixes")
        let short = ShortHome()
        let home = DaemonHome(path: short.path + "/h")
        try home.prepare()
        // A regular file sits at the path of the hook socket. The listener never removes a file that is not a socket.
        FileManager.default.createFile(atPath: home.hookSocketPath, contents: Data())
        let log = DaemonLog(path: home.logPath, maxBytes: 1_048_576, level: .debug, echo: false, clock: fixture.clock)
        let runtime = try await start(home: home, fixture: fixture, log: log)
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: home.socketPath)),
            client: ClientInfo(name: "orch-app", version: "0", instance: "e2e-app"), timing: testTiming())
        await client.start()
        let batch = await waitForReplica(client, withinMs: 5_000) { batch in
            batch.replica.records(MachineRecord.self).first?.record.adapters.contains { $0.name == HookAdapter.adapterName } == true
        }
        let adapter = batch?.replica.records(MachineRecord.self).first?.record.adapters.first { $0.name == HookAdapter.adapterName }
        #expect(adapter?.health == .down)
        #expect(adapter?.detail?.isEmpty == false)
        #expect(batch?.replica.records(AgentRecord.self).isEmpty == false, "the daemon must still show the agents")
        await client.stop()
        await runtime.stop()
    }
}

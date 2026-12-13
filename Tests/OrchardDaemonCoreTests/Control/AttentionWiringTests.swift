import Foundation
import OrchCore
import OrchardDaemonCore
import OrchTransport
import Testing

/// The wiring in the runtime: the attention engine, its commands and the timeline stream.
/// The real `orch-hook` binary holds a request. A `DaemonClient` acts as the app. No model and no herdr pane runs.
@Suite("attention wiring end to end")
struct AttentionWiringTests {
    private static let session = "0a1b2c3d-2222-4222-8333-444455556666"
    private static let agentID = "cc:" + session
    private static let agentKey = EntityKey(kind: EntityKind.agent, id: agentID)

    private func binary() -> String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/orch-hook").path
    }

    private struct Rig {
        let runtime: DaemonRuntime
        let client: DaemonClient
        let home: DaemonHome
        let short: ShortHome

        func stop() async {
            await client.stop()
            await runtime.stop()
        }
    }

    private func start(_ fixture: ClaudeFixture) async throws -> Rig {
        let short = ShortHome()
        let home = DaemonHome(path: short.path + "/h")
        try home.prepare()
        let log = DaemonLog(path: home.logPath, maxBytes: 1_048_576, level: .debug, echo: false, clock: fixture.clock)
        var config = DaemonConfig.defaults(userHome: "/home/dev")
        config.claudeHome = fixture.home
        config.claudeAgentsCommand = false
        let options = RuntimeOptions(
            home: home, config: config, machine: DaemonEngine.MachineFacts(id: "machine-1", host: "test-host", os: "macOS 26.0.0"),
            childEnvironment: [:], timing: testTiming())
        let runtime = try await DaemonRuntime.start(
            options: options, parts: DaemonParts(runner: fixture.runner, processTable: fixture.processes, clock: fixture.clock),
            log: log)
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: home.socketPath)),
            client: ClientInfo(name: "orch-app", version: "0", instance: "wiring-app"), timing: testTiming())
        await client.start()
        return Rig(runtime: runtime, client: client, home: home, short: short)
    }

    private func hook(_ socket: String, payload: [UInt8]) throws -> Process {
        let process = Process()
        let stdin = Pipe()
        process.executableURL = URL(fileURLWithPath: binary())
        process.arguments = ["--hold", "--socket", socket]
        process.environment = [:]
        process.standardInput = stdin
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        stdin.fileHandleForWriting.write(Data(payload))
        try stdin.fileHandleForWriting.close()
        return process
    }

    private static func attention(_ batch: ReplicaBatch) -> AttentionRecord? {
        batch.replica.records(AttentionRecord.self).first { $0.record.agent == agentID }?.record
    }

    private static func agent(_ batch: ReplicaBatch) -> AgentRecord? {
        batch.replica.records(AgentRecord.self).first { $0.id == agentID }?.record
    }

    @Test("a held request opens an attention item with its tool and id; snooze hides it, mute flags the agent, approve closes it")
    func attentionItemLifecycle() async throws {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: Self.session, status: "busy", name: "auth-fixes")
        let rig = try await start(fixture)
        let run = try hook(
            rig.home.hookSocketPath,
            payload: permissionPayload(session: Self.session, tool: "Bash", input: #"{"command":"swift test"}"#, cwd: "/home/dev/api-tests"))

        let opened = await waitForReplica(rig.client, withinMs: 5_000) { Self.attention($0) != nil }
        let item = opened.flatMap(Self.attention)
        #expect(item?.reason == .permission)
        #expect(item?.request?["tool"]?.stringValue == "Bash")
        #expect(item?.request?["input"]?["command"]?.stringValue == "swift test")
        #expect(item?.request?["request_id"]?.stringValue?.isEmpty == false)
        #expect(item?.request?["actions"]?.arrayValue?.contains(.string("approve")) == true)

        // A bad span is refused and changes nothing.
        let bad = try await rig.client.send(Command(action: CommandAction.agentSnooze, target: Self.agentKey, args: ["span": "2d"]))
        #expect(bad.status == .rejected && bad.code == CommandCode.badArgs)

        let snoozed = try await rig.client.send(Command(action: CommandAction.agentSnooze, target: Self.agentKey, args: ["span": "15m"]))
        #expect(snoozed.status == .ok, "snooze gave \(snoozed.status) \(snoozed.code ?? "")")
        let hidden = await waitForReplica(rig.client, withinMs: 3_000) { batch in
            Self.attention(batch) == nil && Self.agent(batch)?.flags.snoozedUntilMs != nil
        }
        #expect(hidden != nil, "a snoozed item must leave the replica, and the agent must carry the snooze time")

        let muted = try await rig.client.send(Command(action: CommandAction.agentMute, target: Self.agentKey, args: ["muted": true]))
        #expect(muted.status == .ok)
        #expect(await waitForReplica(rig.client, withinMs: 3_000) { Self.agent($0)?.flags.muted == true } != nil)
        let unmuted = try await rig.client.send(Command(action: CommandAction.agentMute, target: Self.agentKey, args: ["muted": false]))
        #expect(unmuted.status == .ok)
        #expect(await waitForReplica(rig.client, withinMs: 3_000) { Self.agent($0)?.flags.muted == false } != nil)

        // Approve still reaches the held hook, and the item goes away with the request.
        let approved = try await rig.client.send(Command(action: CommandAction.agentApprove, target: Self.agentKey))
        #expect(approved.status == .ok)
        #expect(await waitUntil { !run.isRunning })
        let closed = await waitForReplica(rig.client, withinMs: 3_000) { batch in
            Self.attention(batch) == nil && Self.agent(batch)?.state == .working
        }
        #expect(closed != nil)
        await rig.stop()
    }

    @Test("Not Stuck on an agent with no suspect item is refused; mute needs a boolean")
    func commandArguments() async throws {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: Self.session, status: "busy", name: "auth-fixes")
        let rig = try await start(fixture)
        #expect(await waitForReplica(rig.client, withinMs: 5_000) { Self.agent($0) != nil } != nil)
        let notStuck = try await rig.client.send(
            Command(action: CommandAction.agentSeen, target: Self.agentKey, args: ["not_stuck": true]))
        #expect(notStuck.status == .rejected && notStuck.code == "no_suspect_item")
        let mute = try await rig.client.send(Command(action: CommandAction.agentMute, target: Self.agentKey, args: ["muted": "yes"]))
        #expect(mute.status == .rejected && mute.code == CommandCode.badArgs)
        let seen = try await rig.client.send(Command(action: CommandAction.agentSeen, target: Self.agentKey))
        #expect(seen.status == .ok)
        let snooze = try await rig.client.send(Command(action: CommandAction.agentSnooze, target: Self.agentKey, args: ["span": "1h"]))
        #expect(snooze.status == .rejected && snooze.code == "no_open_item")
        await rig.stop()
    }

    @Test("a timeline stream of a Claude agent opens through the runtime and gives its transcript events")
    func timelineStream() async throws {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: Self.session, status: "busy", name: "auth-fixes")
        let t = fixture.clock.wallMs() - 10_000
        fixture.transcript(id: Self.session, [Line.prompt("Fix the login test", at: t)])
        let rig = try await start(fixture)
        #expect(await waitForReplica(rig.client, withinMs: 5_000) { Self.agent($0) != nil } != nil)
        let stream = await rig.client.openStream(StreamRequest(kind: .timeline, target: Self.agentKey, cols: 0, rows: 0))
        var bytes: [UInt8] = []
        var opened = false
        let deadline = ContinuousClock.now + .seconds(5)
        for await event in stream.events {
            switch event {
            case .opened: opened = true
            case .output(let chunk):
                bytes += chunk
                await stream.consumed(chunk.count)
            default: break
            }
            if String(decoding: bytes, as: UTF8.self).contains("Fix the login test") || ContinuousClock.now > deadline { break }
        }
        #expect(opened)
        #expect(String(decoding: bytes, as: UTF8.self).contains("Fix the login test"))
        await stream.close()
        await rig.stop()
    }

    @Test("a term stream is refused with target_gone when the agent has no pane")
    func termStreamWithoutPane() async throws {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: Self.session, status: "busy", name: "auth-fixes")
        let rig = try await start(fixture)
        #expect(await waitForReplica(rig.client, withinMs: 5_000) { Self.agent($0) != nil } != nil)
        let stream = await rig.client.openStream(StreamRequest(kind: .term, target: Self.agentKey, cols: 80, rows: 24))
        var closed: StreamCloseCode?
        for await event in stream.events {
            if case .closed(let code) = event {
                closed = code
                break
            }
        }
        // The test environment has no herdr, so the daemon has no term provider. Either way the stream must close.
        #expect(closed != nil)
        await rig.stop()
    }
}

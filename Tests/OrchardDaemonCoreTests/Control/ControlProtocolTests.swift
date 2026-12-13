import Foundation
import OrchCore
import OrchardDaemonCore
import OrchTransport
import Testing

/// A client that speaks the frames by hand, so a test can send a `cmd` with a wrong epoch or a wrong age.
final class RawClient: @unchecked Sendable {
    let link: any Link
    private var decoder = FrameDecoder(expectPreface: true)
    private var queue: [ControlMessage] = []
    private(set) var welcome: Welcome?

    private init(link: any Link) { self.link = link }

    /// Connects, does the handshake and reads the sync to its end.
    static func connect(socketPath: String, instance: String = "raw-1") async throws -> RawClient {
        let link = try await NIOConnector(.unixSocket(path: socketPath)).connect()
        let client = RawClient(link: link)
        let hello = Hello(features: OrchProtocol.Feature.all, client: ClientInfo(name: "orch-app", version: "0", instance: instance))
        try await link.send(OrchProtocol.preface + ControlMessage.hello(hello).encodedFrame())
        while let message = await client.next() {
            if case .welcome(let welcome) = message {
                client.welcome = welcome
                client.decoder.maxControlPayload = welcome.limits.maxControl
            }
            if case .syncEnd = message { return client }
        }
        throw LinkError.closed
    }

    var epoch: String { welcome?.daemon.epoch ?? "" }

    func send(_ message: ControlMessage) async throws {
        try await link.send(message.encodedFrame())
    }

    /// The next control message, or `nil` after 3 s or at the end of the link.
    func next() async -> ControlMessage? {
        let timer = Task { [link] in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            await link.close()
        }
        defer { timer.cancel() }
        while true {
            if !queue.isEmpty { return queue.removeFirst() }
            guard let bytes = await link.receive() else { return nil }
            decoder.append(bytes)
            while let frame = try? decoder.next() {
                if frame.kind == .control, let message = try? ControlMessage.decode(payload: frame.payload) { queue.append(message) }
            }
        }
    }

    /// Sends a command and returns the messages up to its `cmd.result`.
    func command(_ cmd: Cmd) async throws -> (acks: [CmdAck], result: CmdResult?) {
        try await send(.cmd(cmd))
        var acks: [CmdAck] = []
        while let message = await next() {
            switch message {
            case .cmdAck(let ack): acks.append(ack)
            case .cmdResult(let result) where result.id == cmd.id: return (acks, result)
            default: continue
            }
        }
        return (acks, nil)
    }
}

/// A real `DaemonServer` on a unix socket with the router as its command handler.
struct ServerRig {
    let rig = RouterRig()
    let short = ShortHome()
    let server: DaemonServer
    let lookup = ServerEntityLookup()
    let listener: NIOListener
    let calls = Locked<[String]>([])

    var socketPath: String { short.path + "/orchard.sock" }

    init() async throws {
        let calls = self.calls
        let router = CommandRouter(
            broker: rig.broker, lookup: lookup, herdr: rig.herdr, processTable: rig.table, signals: rig.signals, timer: rig.timer,
            diff: nil, audit: rig.audit, clock: rig.clock)
        server = DaemonServer(
            configuration: ServerHub.Configuration(
                daemon: DaemonInfo(version: "0", machineID: "machine-1", epoch: "epoch-1", os: "macOS", startedMs: 0),
                timing: testTiming()),
            handlers: DaemonServer.Handlers(
                command: { request in
                    calls.value.append(request.action)
                    return await router.handle(request)
                }))
        lookup.bind(server)
        listener = try await NIOListener.bind(.unixSocket(path: short.path + "/orchard.sock"))
        await server.serve(listener)
    }

    func stop() async {
        await server.shutdown()
        await listener.close()
    }

    /// Publishes an agent and returns the key and the `rev`.
    func publish(agent id: String, _ record: AgentRecord) async -> (key: EntityKey, rev: UInt64) {
        _ = await server.publish([.put(id: id, record)])
        let key = EntityKey(kind: EntityKind.agent, id: id)
        let rev = await server.store.rev(of: key) ?? 0
        return (key, rev)
    }

    func cmd(
        _ client: RawClient, id: String = UUID().uuidString, action: String, target: EntityKey?, args: JSONValue = .object([:]),
        epoch: String? = nil, ageMs: Int64 = 0, pre: Precondition? = nil
    ) -> Cmd {
        Cmd(id: id, epoch: epoch ?? client.epoch, ageMs: ageMs, target: target, action: action, args: args, pre: pre)
    }
}

@Suite("commands through the protocol")
struct ControlProtocolTests {
    @Test("approve of a held request: cmd.ack, then cmd.result ok with the head, and the hook gets its allow")
    func okPath() async throws {
        let rig = try await ServerRig()
        let (key, rev) = await rig.publish(agent: "cc:s1", waitingAgent())
        let ticket = try rig.rig.hold()
        let client = try await RawClient.connect(socketPath: rig.socketPath)
        let cmd = rig.cmd(client, id: "c-ok", action: "agent.approve", target: key, pre: Precondition(key: key, rev: rev))
        let (acks, result) = try await client.command(cmd)
        #expect(acks == [CmdAck(id: "c-ok", dup: false)])
        #expect(result?.status == .ok)
        #expect(result?.atSeq != nil)
        #expect(await ticket.outcome() == .decided(.allow(updatedInput: nil)))
        await rig.stop()
    }

    @Test("a rejected result: the router refuses an agent that is not in the store, and answers with a reason")
    func rejectedPath() async throws {
        let rig = try await ServerRig()
        let (key, _) = await rig.publish(agent: "cc:s1", waitingAgent(state: .working))
        let client = try await RawClient.connect(socketPath: rig.socketPath)
        let (_, result) = try await client.command(rig.cmd(client, action: "agent.approve", target: key))
        #expect(result?.status == .rejected)
        #expect(result?.code == "no_pending_request")
        #expect(result?.detail?["reason"]?.stringValue?.isEmpty == false)
        await rig.stop()
    }

    @Test("a failed result: herdr fails, and the client gets failed with a code")
    func failedPath() async throws {
        let rig = try await ServerRig()
        let (key, _) = await rig.publish(agent: "cc:s1", waitingAgent())
        rig.rig.herdr.result = .failed("herdr exited with code 1")
        let client = try await RawClient.connect(socketPath: rig.socketPath)
        let (_, result) = try await client.command(rig.cmd(client, action: "agent.interrupt", target: key))
        #expect(result?.status == .failed)
        #expect(result?.code == "herdr_failed")
        await rig.stop()
    }

    @Test("an action that the daemon does not know is rejected as unknown_action, and no handler runs")
    func unknownAction() async throws {
        let rig = try await ServerRig()
        let (key, _) = await rig.publish(agent: "cc:s1", waitingAgent())
        let client = try await RawClient.connect(socketPath: rig.socketPath)
        let (_, result) = try await client.command(rig.cmd(client, action: "agent.dance", target: key))
        #expect(result?.status == .rejected)
        #expect(result?.code == CommandCode.unknownAction)
        #expect(rig.calls.value.isEmpty)
        await rig.stop()
    }

    @Test("an action that the daemon knows and does not support is rejected as unsupported")
    func unsupportedAction() async throws {
        let rig = try await ServerRig()
        let (key, _) = await rig.publish(agent: "cc:s1", waitingAgent())
        let client = try await RawClient.connect(socketPath: rig.socketPath)
        let (_, result) = try await client.command(rig.cmd(client, action: "agent.mute", target: key))
        #expect(result?.status == .rejected)
        #expect(result?.code == "unsupported")
        await rig.stop()
    }

    @Test("a command of an old epoch is rejected as stale_epoch and does not reach the handler")
    func staleEpoch() async throws {
        let rig = try await ServerRig()
        let (key, _) = await rig.publish(agent: "cc:s1", waitingAgent())
        let ticket = try rig.rig.hold()
        let client = try await RawClient.connect(socketPath: rig.socketPath)
        let (acks, result) = try await client.command(rig.cmd(client, action: "agent.approve", target: key, epoch: "epoch-of-an-old-run"))
        #expect(acks.isEmpty)
        #expect(result?.status == .rejected)
        #expect(result?.code == CommandCode.staleEpoch)
        #expect(rig.calls.value.isEmpty)
        #expect(rig.rig.broker.request(id: ticket.id) != nil, "a stale approval must not decide a request")
        await rig.stop()
    }

    @Test("a command older than 30 s is rejected as expired and does not reach the handler")
    func expired() async throws {
        let rig = try await ServerRig()
        let (key, _) = await rig.publish(agent: "cc:s1", waitingAgent())
        _ = try rig.rig.hold()
        let client = try await RawClient.connect(socketPath: rig.socketPath)
        let (_, result) = try await client.command(rig.cmd(client, action: "agent.approve", target: key, ageMs: 30_001))
        #expect(result?.status == .rejected)
        #expect(result?.code == CommandCode.expired)
        #expect(rig.calls.value.isEmpty)
        let fresh = try await client.command(rig.cmd(client, action: "agent.approve", target: key, ageMs: 30_000))
        #expect(fresh.result?.status == .ok, "the limit is 30 s: a command of 30,000 ms still runs")
        await rig.stop()
    }

    @Test("a command with the same id runs one time: the second delivery gets ack dup and the stored result")
    func duplicate() async throws {
        let rig = try await ServerRig()
        let (key, _) = await rig.publish(agent: "cc:s1", waitingAgent())
        _ = try rig.rig.hold()
        let client = try await RawClient.connect(socketPath: rig.socketPath)
        let cmd = rig.cmd(client, id: "same-id", action: "agent.approve", target: key)
        let first = try await client.command(cmd)
        let second = try await client.command(cmd)
        #expect(first.acks == [CmdAck(id: "same-id", dup: false)])
        #expect(second.acks == [CmdAck(id: "same-id", dup: true)])
        #expect(first.result?.status == .ok)
        #expect(second.result == first.result)
        #expect(rig.calls.value == ["agent.approve"], "the handler ran one time")
        #expect(try rig.rig.auditLines().count == 1, "one audit line for one decision")
        await rig.stop()
    }

    @Test("a duplicate from a new connection after a link loss gets the stored result too")
    func duplicateOnNewConnection() async throws {
        let rig = try await ServerRig()
        let (key, _) = await rig.publish(agent: "cc:s1", waitingAgent())
        _ = try rig.rig.hold()
        let first = try await RawClient.connect(socketPath: rig.socketPath, instance: "raw-1")
        let cmd = rig.cmd(first, id: "retry-id", action: "agent.approve", target: key)
        let original = try await first.command(cmd)
        await first.link.close()
        let second = try await RawClient.connect(socketPath: rig.socketPath, instance: "raw-1")
        let retry = try await second.command(cmd)
        #expect(retry.acks.first?.dup == true)
        #expect(retry.result == original.result)
        #expect(rig.calls.value.count == 1)
        await rig.stop()
    }

    @Test("a precondition that does not hold is rejected with the current rev, and nothing runs")
    func preconditionFailed() async throws {
        let rig = try await ServerRig()
        let (key, rev) = await rig.publish(agent: "cc:s1", waitingAgent())
        let ticket = try rig.rig.hold()
        let client = try await RawClient.connect(socketPath: rig.socketPath)
        let cmd = rig.cmd(client, action: "agent.approve", target: key, pre: Precondition(key: key, rev: rev + 5))
        let (acks, result) = try await client.command(cmd)
        #expect(acks.count == 1)
        #expect(result?.status == .rejected)
        #expect(result?.code == CommandCode.preconditionFailed)
        #expect(result?.detail?["rev"]?.intValue == Int64(rev))
        #expect(rig.calls.value.isEmpty)
        #expect(rig.rig.broker.request(id: ticket.id) != nil)
        await rig.stop()
    }
}

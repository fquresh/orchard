import Foundation
import OrchCore
import OrchTransport
import Testing

/// The drivers over real links: a unix socket and TCP on `127.0.0.1`.
@Suite("Drivers over real links")
struct DriverLinkTests {
    @Test("connect, sync, one command and one stream", arguments: Transport.allCases)
    func endToEnd(transport: Transport) async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        let daemon = TestDaemon()
        let (listener, connector) = try await transport.listen(in: directory)
        await daemon.server.serve(listener)
        await daemon.server.publish([agentPut("auth-fixes"), agentPut("api-tests")])

        let client = testClient(connector)
        await client.start()
        await waitUntil("the link is live") { await client.status.state == .live }
        #expect(await client.replica.count == 2)
        #expect(await client.replica.allEntities == daemon.server.store.allEntities)
        #expect(await client.status.daemon?.epoch == "epoch-1")

        // A change of the daemon arrives with no request of the client.
        await daemon.server.publish([agentPut("auth-fixes", "Bash: swift build"), .delete(agentKey("api-tests"))])
        await waitUntil("the replica has the change") { await client.replica.cursor?.seq == 4 }
        #expect(await client.replica.allEntities == daemon.server.store.allEntities)
        #expect(await client.replica.count == 1)

        // One command.
        let outcome = try await client.send(Command(action: CommandAction.agentApprove, target: agentKey("auth-fixes")))
        #expect(outcome.status == .ok)
        #expect(await daemon.commands.runs == [outcome.id: 1])
        let request = await daemon.commands.requests.first
        #expect(request?.action == CommandAction.agentApprove)
        #expect(request?.target == agentKey("auth-fixes"))
        #expect(request?.client.instance == "app-1")
        #expect(request?.peer.via == (transport == .unixSocket ? .unix : .tailnet))
        let failed = try await client.send(Command(action: "test.fail", target: nil))
        #expect(failed.status == .failed)
        #expect(failed.code == "no_agent")

        // One stream.
        let stream = await client.openStream(
            StreamRequest(kind: .term, target: agentKey("auth-fixes"), cols: 80, rows: 24, mode: .readWrite))
        let view = ViewLog()
        let viewTask = runView(stream, log: view)
        await waitUntil("the first snapshot is complete") { await view.snapshots == 1 }
        let name = try #require(await view.info?.stream)
        #expect(await daemon.terminals.names == [name])
        await daemon.terminals.emit(name, count: 1_000)
        await daemon.terminals.emit(name, count: 300_000)
        await waitUntil("the view has each byte") { await view.position == 301_000 }
        #expect(await view.contentFaults == 0)
        #expect(await stream.sendInput([1, 2, 3]))
        await waitUntil("the input arrived") { await daemon.terminals.terminals[name]?.input == [1, 2, 3] }
        await stream.resize(cols: 100, rows: 30)
        await waitUntil("the size in effect arrived") { await view.sizes.last == [100, 30] }
        await stream.close()
        await waitUntil("the provider closed the stream") { await daemon.terminals.closed == [name] }
        await viewTask.value
        #expect(await daemon.server.streamCount == 0)

        await client.stop()
        #expect(await client.status.state == .disabled)
        await waitUntil("the daemon has no client") { await daemon.server.clientCount == 0 }
        await daemon.server.shutdown()
    }

    @Test("after a daemon restart with a new epoch the client dials again and replaces its replica with a snapshot")
    func restartWithNewEpoch() async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        let path = directory.path + "/d.sock"
        let timing = fastTiming()
        let first = TestDaemon(epoch: "epoch-1", timing: timing)
        await first.server.serve(try await NIOListener.bind(.unixSocket(path: path)))
        await first.server.publish([agentPut("auth-fixes"), agentPut("api-tests")])

        let client = testClient(NIOConnector(.unixSocket(path: path)), timing: timing)
        let log = StatusLog()
        let recorder = await recordStatuses(of: client, into: log)
        await client.start()
        await waitUntil("the link is live") { await client.status.state == .live }
        #expect(await client.replica.count == 2)
        let oldCursor = try #require(await client.replica.cursor)
        #expect(oldCursor.epoch == "epoch-1")

        // The daemon stops: each client gets bye shutdown, and the socket file goes away.
        await first.server.shutdown()
        await waitUntil("the client saw bye shutdown") {
            await log.contains { status in
                if case .bye(let bye)? = status.lastEnd { return bye.code == .shutdown }
                return false
            }
        }
        #expect(await client.status.state != .live)
        // While no daemon listens, the replica keeps its content for the UI.
        #expect(await client.replica.count == 2)

        // A new daemon process starts with a new epoch and other entities.
        let second = TestDaemon(epoch: "epoch-2", timing: timing)
        await second.server.publish([agentPut("auth-fixes", "Bash: swift test"), agentPut("docs-pass")])
        await second.server.serve(try await NIOListener.bind(.unixSocket(path: path)))
        await waitUntil("the client is live on the new daemon") {
            let state = await client.status.state
            let epoch = await client.status.daemon?.epoch
            return state == .live && epoch == "epoch-2"
        }
        await waitUntil("the replica equals the new store") {
            await client.replica.allEntities == second.server.store.allEntities
        }
        #expect(await client.replica.entity(agentKey("api-tests")) == nil)
        #expect(await client.replica.cursor?.epoch == "epoch-2")

        // A delta and a command on the new daemon.
        await second.server.publish([.delete(agentKey("docs-pass"))])
        await waitUntil("the delta arrived") { await client.replica.count == 1 }
        let outcome = try await client.send(Command(action: CommandAction.agentApprove, target: agentKey("auth-fixes")))
        #expect(outcome.status == .ok)
        #expect(await second.commands.total == 1)
        #expect(await first.commands.total == 0)

        await client.stop()
        recorder.cancel()
        await second.server.shutdown()
    }
}

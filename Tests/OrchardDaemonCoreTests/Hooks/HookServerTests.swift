import Foundation
import OrchCore
import OrchardDaemonCore
import OrchTransport
import Testing

/// Polls a condition every 5 ms, up to `withinMs`. A loopback integration test uses it with a stated bound.
func waitUntil(withinMs: Int64 = 3_000, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .milliseconds(withinMs)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}

/// Reads a link until its end and returns all bytes. The call is bounded by the end of the link.
func readAll(_ link: any Link) async -> [UInt8] {
    var all: [UInt8] = []
    while let bytes = await link.receive() { all += bytes }
    return all
}

@Suite("hook server")
struct HookServerTests {
    private struct Rig {
        let short = ShortHome()
        let clock = FakeClock()
        let broker: PermissionBroker
        let server: HookServer
        let events = Locked<[HookEvent]>([])
        let socketPath: String

        init(maxOpen: Int = PermissionBroker.defaultMaxOpen) async throws {
            broker = PermissionBroker(clock: clock, maxOpen: maxOpen)
            let events = self.events
            server = HookServer(broker: broker, onEvent: { events.value.append($0) })
            socketPath = short.path + "/hook.sock"
            try await server.start(socketPath: socketPath)
        }

        func connect() async throws -> any Link {
            try await NIOConnector(.unixSocket(path: socketPath)).connect()
        }
    }

    @Test("a held PermissionRequest gets the allow reply after approve, and the daemon closes the link")
    func heldThenApproved() async throws {
        let rig = try await Rig()
        let link = try await rig.connect()
        let payload = permissionPayload()
        try await link.send(HookWire.header(length: payload.count) + payload)
        #expect(await waitUntil { rig.broker.open.count == 1 })
        let request = try #require(rig.broker.open.first)
        #expect(request.toolName == "Bash")
        _ = rig.broker.resolve(id: request.id, decision: .allow(updatedInput: nil))
        let reply = await readAll(link)
        let value = try JSONValue.parse(reply)
        #expect(value["hookSpecificOutput"]?["decision"]?["behavior"]?.stringValue == "allow")
        await rig.server.stop()
    }

    @Test("a held PermissionRequest gets the deny reply after deny")
    func heldThenDenied() async throws {
        let rig = try await Rig()
        let link = try await rig.connect()
        let payload = permissionPayload()
        try await link.send(HookWire.header(length: payload.count) + payload)
        #expect(await waitUntil { rig.broker.open.count == 1 })
        let id = try #require(rig.broker.open.first?.id)
        _ = rig.broker.resolve(id: id, decision: .deny(message: "no", interrupt: false))
        let value = try JSONValue.parse(await readAll(link))
        #expect(value["hookSpecificOutput"]?["decision"]?["behavior"]?.stringValue == "deny")
        await rig.server.stop()
    }

    @Test("a timed out request gets an empty reply, so the terminal asks the user")
    func timedOutGetsEmptyReply() async throws {
        let rig = try await Rig()
        let link = try await rig.connect()
        let payload = permissionPayload()
        try await link.send(HookWire.header(length: payload.count) + payload)
        #expect(await waitUntil { rig.broker.open.count == 1 })
        // The fake clock moves 10 minutes. The expiry runs by hand, so the test waits for no timer.
        rig.clock.advance(ms: PermissionBroker.defaultTimeoutMs)
        #expect(rig.broker.expire().count == 1)
        #expect(await readAll(link).isEmpty)
        await rig.server.stop()
    }

    @Test("when the client closes while its request waits, the request is cancelled")
    func clientClosesWhileHeld() async throws {
        let rig = try await Rig()
        let link = try await rig.connect()
        let payload = permissionPayload()
        try await link.send(HookWire.header(length: payload.count) + payload)
        #expect(await waitUntil { rig.broker.open.count == 1 })
        await link.close()
        #expect(await waitUntil { rig.broker.open.isEmpty })
        await rig.server.stop()
    }

    @Test("a telemetry event gets an empty reply at once, and the event reaches the sink")
    func telemetryEvent() async throws {
        let rig = try await Rig()
        let link = try await rig.connect()
        let payload = Array(#"{"session_id":"s9","hook_event_name":"Stop","cwd":"/work/api-tests"}"#.utf8)
        try await link.send(HookWire.header(length: payload.count) + payload)
        #expect(await readAll(link).isEmpty)
        #expect(rig.events.value.map(\.name) == ["Stop"])
        #expect(rig.broker.open.isEmpty)
        await rig.server.stop()
    }

    @Test("a bad header, a bad payload and a full table end with an empty reply and no held request")
    func badRequests() async throws {
        let rig = try await Rig(maxOpen: 1)
        let garbage = try await rig.connect()
        try await garbage.send(Array("GET / HTTP/1.1\r\n\r\n".utf8))
        #expect(await readAll(garbage).isEmpty)

        let notJSON = try await rig.connect()
        try await notJSON.send(HookWire.header(length: 3) + Array("abc".utf8))
        #expect(await readAll(notJSON).isEmpty)

        let first = try await rig.connect()
        let payload = permissionPayload()
        try await first.send(HookWire.header(length: payload.count) + payload)
        #expect(await waitUntil { rig.broker.open.count == 1 })
        let second = try await rig.connect()
        let other = permissionPayload(session: "other")
        try await second.send(HookWire.header(length: other.count) + other)
        #expect(await readAll(second).isEmpty)
        #expect(rig.broker.open.count == 1)
        await first.close()
        await rig.server.stop()
    }

    @Test("a stop cancels the requests that still wait")
    func stopCancels() async throws {
        let rig = try await Rig()
        let link = try await rig.connect()
        let payload = permissionPayload()
        try await link.send(HookWire.header(length: payload.count) + payload)
        #expect(await waitUntil { rig.broker.open.count == 1 })
        await rig.server.stop()
        #expect(rig.broker.open.isEmpty)
        #expect(await readAll(link).isEmpty)
    }
}

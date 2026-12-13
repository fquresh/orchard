import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

@Suite("permission broker")
struct PermissionBrokerTests {
    private func event(session: String = "sess-1", tool: String = "Bash") throws -> HookEvent {
        try HookEvent.parse(permissionPayload(session: session, tool: tool)).get()
    }

    @Test("overlapping requests on one agent retain independent identities across attention ticks")
    func replacementAcrossTicks() throws {
        let clock = FakeClock()
        let broker = PermissionBroker(clock: clock)
        let engine = DaemonEngine(
            machine: .init(id: "machine", host: "test", os: "test"),
            adapters: [HookAdapter(broker: broker)], git: nil, clock: clock,
            heldRequests: { broker.open })
        func visibleRequest() -> String? {
            for change in engine.tick().changes {
                if case .put(let key, let fields) = change, key.kind == EntityKind.attention {
                    return fields["request"]?["request_id"]?.stringValue
                }
            }
            return nil
        }
        let first = try #require(broker.hold(try event()))
        #expect(visibleRequest() == first.id)
        clock.advance(ms: 1)
        let next = try #require(broker.hold(try event()))
        #expect(visibleRequest() == first.id)
        broker.cancel(id: first.id)
        #expect(visibleRequest() == next.id)
        #expect(broker.resolve(id: first.id, decision: .allow(updatedInput: nil)) == .unknown)
        #expect(visibleRequest() == next.id)
        broker.cancel(id: next.id)
    }

    @Test("a held request is approved: the waiting task gets the decision")
    func approved() async throws {
        let broker = PermissionBroker(clock: FakeClock())
        let ticket = try #require(broker.hold(try event()))
        #expect(broker.open.count == 1)
        let resolution = broker.resolve(id: ticket.id, decision: .allow(updatedInput: nil))
        guard case .delivered(let request) = resolution else {
            Issue.record("not delivered")
            return
        }
        #expect(request.toolName == "Bash")
        #expect(request.agentID == "cc:sess-1")
        #expect(await ticket.outcome() == .decided(.allow(updatedInput: nil)))
        #expect(broker.open.isEmpty)
    }

    @Test("a held request is denied with a message")
    func denied() async throws {
        let broker = PermissionBroker(clock: FakeClock())
        let ticket = try #require(broker.hold(try event()))
        _ = broker.resolve(id: ticket.id, decision: .deny(message: "no", interrupt: true))
        #expect(await ticket.outcome() == .decided(.deny(message: "no", interrupt: true)))
    }

    @Test("a request that waits for the timeout ends as timed out with the fake clock, and not before")
    func timedOut() async throws {
        let clock = FakeClock()
        let broker = PermissionBroker(clock: clock, timeoutMs: 600_000)
        let ticket = try #require(broker.hold(try event()))
        clock.advance(ms: 599_999)
        #expect(broker.expire().isEmpty)
        #expect(broker.open.count == 1)
        clock.advance(ms: 1)
        #expect(broker.expire().map(\.id) == [ticket.id])
        #expect(await ticket.outcome() == .timedOut)
        #expect(broker.open.isEmpty)
    }

    @Test("the default timeout is 10 minutes")
    func defaultTimeout() {
        #expect(PermissionBroker.defaultTimeoutMs == 600_000)
    }

    @Test("the first outcome wins: a decision after a timeout, a cancel or another decision changes nothing")
    func firstWins() async throws {
        let clock = FakeClock()
        let broker = PermissionBroker(clock: clock, timeoutMs: 1_000)
        let ticket = try #require(broker.hold(try event()))
        clock.advance(ms: 1_000)
        broker.expire()
        #expect(broker.resolve(id: ticket.id, decision: .allow(updatedInput: nil)) == .unknown)
        broker.cancel(id: ticket.id)
        #expect(await ticket.outcome() == .timedOut)

        let second = try #require(broker.hold(try event()))
        _ = broker.resolve(id: second.id, decision: .deny(message: "first", interrupt: false))
        #expect(broker.resolve(id: second.id, decision: .allow(updatedInput: nil)) == .unknown)
        #expect(await second.outcome() == .decided(.deny(message: "first", interrupt: false)))
    }

    @Test("a cancelled request ends as cancelled")
    func cancelled() async throws {
        let broker = PermissionBroker(clock: FakeClock())
        let ticket = try #require(broker.hold(try event()))
        broker.cancel(id: ticket.id)
        #expect(await ticket.outcome() == .cancelled)
    }

    @Test("a task that waits before the decision wakes up with it")
    func waiterWakes() async throws {
        let broker = PermissionBroker(clock: FakeClock())
        let ticket = try #require(broker.hold(try event()))
        async let outcome = ticket.outcome()
        // The decision comes from another task, after the wait may have started.
        Task { _ = broker.resolve(id: ticket.id, decision: .allow(updatedInput: nil)) }
        #expect(await outcome == .decided(.allow(updatedInput: nil)))
    }

    @Test("the table is bounded: the request above the limit gets no hold")
    func bounded() throws {
        let broker = PermissionBroker(clock: FakeClock(), maxOpen: 2)
        #expect(broker.hold(try event(session: "a")) != nil)
        #expect(broker.hold(try event(session: "b")) != nil)
        #expect(broker.hold(try event(session: "c")) == nil)
    }

    @Test("an unknown request ID is not delivered")
    func unknownID() {
        let broker = PermissionBroker(clock: FakeClock())
        #expect(broker.resolve(id: "nope", decision: .allow(updatedInput: nil)) == .unknown)
    }

    @Test("the kind follows the tool: AskUserQuestion is a question and ExitPlanMode is a plan")
    func kinds() throws {
        let broker = PermissionBroker(clock: FakeClock())
        _ = broker.hold(try event(session: "a", tool: "Bash"))
        _ = broker.hold(try event(session: "b", tool: "AskUserQuestion"))
        _ = broker.hold(try event(session: "c", tool: "ExitPlanMode"))
        #expect(broker.open.map(\.kind) == [.permission, .question, .plan])
    }

    @Test("onChange runs after a hold, a decision, a cancel and an expiry")
    func notifies() throws {
        let count = Locked(0)
        let clock = FakeClock()
        let broker = PermissionBroker(clock: clock, timeoutMs: 10) { count.value += 1 }
        let one = try #require(broker.hold(try event(session: "a")))
        _ = broker.resolve(id: one.id, decision: .allow(updatedInput: nil))
        let two = try #require(broker.hold(try event(session: "b")))
        broker.cancel(id: two.id)
        _ = broker.hold(try event(session: "c"))
        clock.advance(ms: 10)
        broker.expire()
        #expect(count.value == 6)
    }
}

@Suite("request detail for an attention item")
struct RequestDetailTests {
    private func request(tool: String = "Bash", input: String) throws -> PermissionBroker.Request {
        let broker = PermissionBroker(clock: FakeClock())
        _ = broker.hold(try HookEvent.parse(permissionPayload(session: "s1", tool: tool, input: input)).get())
        return try #require(broker.open.first)
    }

    @Test("the detail names the request, the kind and the tool, and holds the input")
    func basic() throws {
        let held = try request(input: #"{"command":"ls -la"}"#)
        let detail = held.detail
        #expect(detail["id"]?.stringValue == held.id)
        #expect(held.id.utf8.count <= 64)
        let restarted = try request(input: #"{"command":"ls -la"}"#)
        #expect(restarted.id != held.id)
        #expect(detail["kind"]?.stringValue == "permission")
        #expect(detail["tool"]?.stringValue == "Bash")
        #expect(detail["input"]?["command"]?.stringValue == "ls -la")
        #expect(detail["truncated"]?.boolValue == false)
    }

    @Test("a long string, a long array and a deep object are cut, and the detail says so")
    func clipped() throws {
        let long = String(repeating: "x", count: 5_000)
        let items = (0..<100).map(String.init).joined(separator: ",")
        let deep = String(repeating: #"{"a":"#, count: 10) + "1" + String(repeating: "}", count: 10)
        let detail = try request(tool: "Write", input: #"{"content":"\#(long)","list":[\#(items)],"deep":\#(deep)}"#).detail
        #expect(detail["truncated"]?.boolValue == true)
        #expect(detail["input"]?["content"]?.stringValue?.count == PermissionBroker.Request.maxDetailString)
        #expect(detail["input"]?["list"]?.arrayValue?.count == PermissionBroker.Request.maxDetailItems)
        #expect(detail.encodedByteCount < 16_384)
    }

    @Test("the clip changes the copy and never the held input")
    func heldInputStaysWhole() throws {
        let long = String(repeating: "x", count: 5_000)
        let held = try request(tool: "Write", input: #"{"content":"\#(long)"}"#)
        _ = held.detail
        #expect(held.toolInput["content"]?.stringValue?.count == 5_000)
    }
}

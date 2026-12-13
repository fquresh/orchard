import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

@Suite("hook reply")
struct HookReplyTests {
    private func parse(_ bytes: [UInt8]) throws -> JSONValue { try JSONValue.parse(bytes) }

    @Test("allow has the shape that Claude Code accepts (probe P9)")
    func allowShape() throws {
        let value = try parse(HookReply.bytes(for: .allow(updatedInput: nil)))
        #expect(value["hookSpecificOutput"]?["hookEventName"]?.stringValue == "PermissionRequest")
        #expect(value["hookSpecificOutput"]?["decision"]?["behavior"]?.stringValue == "allow")
        #expect(value["hookSpecificOutput"]?["decision"]?["updatedInput"] == nil)
        #expect(String(decoding: HookReply.bytes(for: .allow(updatedInput: nil)), as: UTF8.self)
            == #"{"hookSpecificOutput":{"decision":{"behavior":"allow"},"hookEventName":"PermissionRequest"}}"#)
    }

    @Test("deny carries the message, and interrupt only when asked")
    func denyShape() throws {
        let plain = try parse(HookReply.bytes(for: .deny(message: "not now", interrupt: false)))
        #expect(plain["hookSpecificOutput"]?["decision"]?["behavior"]?.stringValue == "deny")
        #expect(plain["hookSpecificOutput"]?["decision"]?["message"]?.stringValue == "not now")
        #expect(plain["hookSpecificOutput"]?["decision"]?["interrupt"] == nil)
        let stop = try parse(HookReply.bytes(for: .deny(message: "stop", interrupt: true)))
        #expect(stop["hookSpecificOutput"]?["decision"]?["interrupt"]?.boolValue == true)
    }

    @Test("a long deny message is cut at 1,024 bytes on a character boundary")
    func clipsMessage() throws {
        let long = String(repeating: "é", count: 2_000)
        let value = try parse(HookReply.bytes(for: .deny(message: long, interrupt: false)))
        let message = try #require(value["hookSpecificOutput"]?["decision"]?["message"]?.stringValue)
        #expect(message.utf8.count <= HookReply.maxMessageBytes)
        #expect(message.utf8.count > 1_000)
    }

    @Test("an answer adds the answers object to the tool input and keeps the questions")
    func answerInput() throws {
        let input: JSONValue = ["questions": [["question": "Which?", "options": ["a", "b"]]]]
        let updated = HookReply.answerInput(toolInput: input, answers: ["Which?": "a"])
        #expect(updated["answers"]?["Which?"]?.stringValue == "a")
        #expect(updated["questions"] == input["questions"])
        let value = try parse(HookReply.bytes(for: .allow(updatedInput: updated)))
        #expect(value["hookSpecificOutput"]?["decision"]?["updatedInput"]?["answers"]?["Which?"]?.stringValue == "a")
    }
}

@Suite("hook adapter")
struct HookAdapterTests {
    @Test("an open request makes one needs_input observation at the hook tier, and a closed one makes none")
    func observation() throws {
        let clock = FakeClock()
        let broker = PermissionBroker(clock: clock)
        let adapter = HookAdapter(broker: broker)
        #expect(adapter.refresh().observations.isEmpty)
        let ticket = try #require(broker.hold(try HookEvent.parse(permissionPayload(session: "s1", tool: "Bash")).get()))
        let report = adapter.refresh()
        let observation = try #require(report.observations.first)
        #expect(report.observations.count == 1)
        #expect(observation.entityID == "cc:s1")
        #expect(observation.ref.sessionID == "s1")
        #expect(observation.claim.state == .needsInput)
        #expect(observation.claim.substate == .permission)
        #expect(observation.claim.tier == .hook)
        #expect(observation.claim.confidence == .high)
        #expect(observation.facts.capabilities == [.approve])
        #expect(observation.facts.activity == "wants to use Bash")
        _ = broker.resolve(id: ticket.id, decision: .allow(updatedInput: nil))
        #expect(adapter.refresh().observations.isEmpty)
    }

    @Test("a question adds the answer capability and the question substate")
    func question() throws {
        let broker = PermissionBroker(clock: FakeClock())
        _ = broker.hold(try HookEvent.parse(permissionPayload(session: "s2", tool: "AskUserQuestion")).get())
        let observation = try #require(HookAdapter(broker: broker).refresh().observations.first)
        #expect(observation.claim.substate == .question)
        #expect(observation.facts.capabilities == [.approve, .answer])
    }

    @Test("two requests of one session give one observation")
    func oneObservationForOneSession() throws {
        let broker = PermissionBroker(clock: FakeClock())
        _ = broker.hold(try HookEvent.parse(permissionPayload(session: "s3", tool: "Bash")).get())
        _ = broker.hold(try HookEvent.parse(permissionPayload(session: "s3", tool: "Edit")).get())
        #expect(HookAdapter(broker: broker).refresh().observations.count == 1)
    }

    @Test("the reducer shows Needs you over a working claim of the session file, and Working again after the decision")
    func reducerRaisesTheAgent() throws {
        let clock = FakeClock()
        let broker = PermissionBroker(clock: clock)
        let adapter = HookAdapter(broker: broker)
        let working = AgentObservation(
            ref: AgentRef(adapter: "claude-code", nativeID: "s4", sessionID: "s4", pids: [4242], cwd: "/work/api-tests", agent: "claude"),
            entityID: "cc:s4", identity: .firstParty, facts: AgentFacts(title: "api-tests", harness: "claude-code", pid: 4242),
            claim: StateClaim(state: .working, confidence: .high, evidence: "session file: busy", tier: .firstParty))
        var reducer = AgentReducer()
        func state() -> AgentState? {
            reducer.reduce([working] + adapter.refresh().observations, now: clock.now(), wallMs: clock.wallMs()).agents["cc:s4"]?.state
        }
        #expect(state() == .working)
        let ticket = try #require(broker.hold(try HookEvent.parse(permissionPayload(session: "s4")).get()))
        #expect(state() == .needsInput)
        _ = broker.resolve(id: ticket.id, decision: .allow(updatedInput: nil))
        #expect(state() == .working)
    }
}

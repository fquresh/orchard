import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

/// A synthetic `PermissionRequest` payload. No real name, path or prompt.
func permissionPayload(
    session: String = "sess-1", tool: String = "Bash", input: String = #"{"command":"ls -la"}"#, cwd: String = "/work/api-tests"
) -> [UInt8] {
    Array(
        #"{"session_id":"\#(session)","transcript_path":"/work/t.jsonl","cwd":"\#(cwd)","hook_event_name":"PermissionRequest","tool_name":"\#(tool)","tool_input":\#(input),"permission_mode":"default"}"#
            .utf8)
}

@Suite("hook event parser")
struct HookEventTests {
    @Test("a PermissionRequest payload gives the event with its tool and input")
    func parsesPermissionRequest() throws {
        let event = try HookEvent.parse(permissionPayload()).get()
        #expect(event.name == "PermissionRequest")
        #expect(event.sessionID == "sess-1")
        #expect(event.agentID == "cc:sess-1")
        #expect(event.toolName == "Bash")
        #expect(event.toolInput?["command"]?.stringValue == "ls -la")
        #expect(event.cwd == "/work/api-tests")
        #expect(event.permissionMode == "default")
    }

    @Test("unknown fields are ignored and a tool input that is not an object is dropped")
    func toleratesOddFields() throws {
        let bytes = Array(#"{"session_id":"s","hook_event_name":"PreToolUse","tool_input":[1,2],"future_field":{"a":1}}"#.utf8)
        let event = try HookEvent.parse(bytes).get()
        #expect(event.toolInput == nil)
        #expect(event.name == "PreToolUse")
    }

    @Test("bad payloads fail with a reason and never crash", arguments: [
        "", "not json", "[]", #"{"hook_event_name":"Stop"}"#, #"{"session_id":"s"}"#,
        #"{"session_id":"../../etc","hook_event_name":"Stop"}"#, #"{"session_id":"a b","hook_event_name":"Stop"}"#,
        #"{"session_id":"","hook_event_name":"Stop"}"#,
    ])
    func rejectsBadPayloads(text: String) {
        if case .success = HookEvent.parse(Array(text.utf8)) { Issue.record("accepted: \(text)") }
    }

    @Test("a session ID with more than 128 bytes is refused, because it becomes part of an entity id")
    func longSessionID() {
        let long = String(repeating: "a", count: 129)
        if case .success = HookEvent.parse(Array(#"{"session_id":"\#(long)","hook_event_name":"Stop"}"#.utf8)) {
            Issue.record("accepted a long session id")
        }
    }

    @Test("a payload that nests deeper than the limit is refused")
    func deepNesting() {
        let deep = String(repeating: "[", count: 200) + String(repeating: "]", count: 200)
        let text = #"{"session_id":"s","hook_event_name":"PreToolUse","tool_input":{"x":\#(deep)}}"#
        if case .success = HookEvent.parse(Array(text.utf8)) { Issue.record("accepted deep nesting") }
    }
}

@Suite("hook wire format")
struct HookWireTests {
    private func request(_ payload: [UInt8]) -> [UInt8] { HookWire.header(length: payload.count) + payload }

    @Test("a request that arrives in single bytes completes after its last byte")
    func completesInParts() {
        let payload = permissionPayload()
        var reader = HookWire.RequestReader()
        var last: HookWire.RequestReader.Status = .needMore
        for byte in request(payload) { last = reader.append([byte]) }
        #expect(last == .complete(payload: payload))
    }

    @Test("an empty payload is a complete request")
    func emptyPayload() {
        var reader = HookWire.RequestReader()
        #expect(reader.append(HookWire.header(length: 0)) == .complete(payload: []))
    }

    @Test("a wrong header, a length above the limit and bytes after the payload are invalid", arguments: [
        "GET / HTTP/1.1\n", "ORCH-HOOK 2 5\nhello", "ORCH-HOOK 1 -5\nhello", "ORCH-HOOK 1 99999999\n", "ORCH-HOOK 1 x\n",
        "ORCH-HOOK 1 3\nhello", "ORCH-HOOK 1\n",
    ])
    func invalid(text: String) {
        var reader = HookWire.RequestReader()
        guard case .invalid = reader.append(Array(text.utf8)) else {
            Issue.record("not invalid: \(text)")
            return
        }
    }

    @Test("a header line without a line feed is invalid at the header limit")
    func longHeader() {
        var reader = HookWire.RequestReader()
        guard case .invalid = reader.append([UInt8](repeating: 0x41, count: HookWire.maxHeaderBytes)) else {
            Issue.record("a long header was accepted")
            return
        }
    }
}

import OrchCore
import Testing

@Suite("Control messages")
struct ControlMessageTests {
    /// One sample of each message, with invented values.
    static let samples: [ControlMessage] = [
        .hello(
            Hello(
                features: OrchProtocol.Feature.all,
                client: ClientInfo(name: "orch-app", version: "0.1.0", instance: "6f1c0f7e-9d0e-4b62-a8a4-0d2f6f1f2a10"),
                resume: SyncCursor(epoch: "b3b0c1de-52a7-4d0c-8a57-3f0e6a9d2c11", seq: 1841))),
        .hello(Hello(features: [], client: ClientInfo(name: "orchctl", version: "0.1.0", instance: "i-2"))),
        .welcome(sampleWelcome()),
        .reject(Reject(code: .version, msg: "this daemon needs protocol 2 or later", proto: ProtoRange(min: 2, max: 3))),
        .reject(Reject(code: .forbidden, node: "nNODExxxxCNTRL")),
        .reject(Reject(code: .busy)),
        .reject(Reject(code: .notReady)),
        .syncBegin(SyncBegin(mode: .snapshot, epoch: "e1", head: 1840)),
        .syncBegin(SyncBegin(mode: .delta, epoch: "e1", from: 1841, head: 1850)),
        .syncItems([
            .put(seq: 1846, key: EntityKey(kind: "agent", id: "cc:6d0e"), data: ["state": "working"]),
            .del(seq: 1849, key: EntityKey(kind: "agent", id: "cc:11aa")),
            .event(seq: 1850, name: "agent.turn_done", data: ["agent": "cc:6d0e"], tsMs: 1_765_400_125_000),
        ]),
        .syncEnd(SyncEnd(head: 1850, eventsLost: false)),
        .delta([.del(seq: 1851, key: EntityKey(kind: "attention", id: "att:90"))]),
        .cmd(
            Cmd(
                id: "7c9e6679-7425-40de-944b-e07fc1f90ae7", epoch: "e1", ageMs: 140,
                target: EntityKey(kind: "agent", id: "cc:6d0e"), action: "agent.approve", args: ["scope": "once"],
                pre: Precondition(key: EntityKey(kind: "attention", id: "att:90"), rev: 1850))),
        .cmd(Cmd(id: "c-2", epoch: "e1", ageMs: 0, target: nil, action: "agent.seen")),
        .cmdAck(CmdAck(id: "c-1", dup: false)),
        .cmdResult(CmdResult(id: "c-1", status: .ok, atSeq: 1852)),
        .cmdResult(CmdResult(id: "c-1", status: .rejected, code: CommandCode.preconditionFailed, detail: ["rev": 1860])),
        .cmdResult(CmdResult(id: "c-1", status: .failed, code: "herdr_error", detail: ["exit": 2])),
        .streamOpen(
            StreamOpen(
                sid: 3, kind: .term, target: EntityKey(kind: "agent", id: "cc:6d0e"), cols: 180, rows: 48, window: 65_536,
                mode: .readWrite)),
        .streamOpen(
            StreamOpen(
                sid: 4, kind: .timeline, target: EntityKey(kind: "agent", id: "cc:6d0e"), cols: 0, rows: 0, window: 65_536,
                mode: .readOnly, resume: StreamResume(stream: "s-5f2a", offset: 951_041))),
        .streamOpened(
            StreamOpened(sid: 3, stream: "s-5f2a", resumed: false, offset: 918_273, cols: 180, rows: 48, snapshot: .screen)),
        .streamCredit(StreamCredit(sid: 3, bytes: 32_768)),
        .streamResize(StreamDimensions(sid: 3, cols: 200, rows: 50)),
        .streamSize(StreamDimensions(sid: 3, cols: 200, rows: 50)),
        .streamClose(sid: 3),
        .streamClosed(StreamClosed(sid: 3, code: .closed)),
        .streamClosed(StreamClosed(sid: 3, code: .targetGone)),
        .ping(n: 412),
        .pong(n: 412, head: 1852),
        .error(ErrorMessage(code: .unknownStream, ref: ["sid": 9])),
        .error(ErrorMessage(code: .badMessage, msg: "cmd: field 'id' is missing")),
        .bye(Bye(code: .sleep)),
        .bye(Bye(code: .protocolError, msg: "unknown frame kind 3")),
    ]

    @Test("each message survives a round trip", arguments: samples)
    func roundTrip(message: ControlMessage) throws {
        let payload = message.payload()
        #expect(try ControlMessage.decode(payload: payload) == message)
        #expect(try ControlMessage.decode(payload: payload).payload() == payload)
        let frame = message.encodedFrame()
        var decoder = FrameDecoder(expectPreface: false, maxControlPayload: 1_048_576)
        decoder.append(frame)
        #expect(try decoder.next() == Frame(kind: .control, payload: payload))
    }

    @Test("the samples cover each message type")
    func coverage() {
        let types = Set(Self.samples.map(\.type))
        #expect(types == [
            "hello", "welcome", "reject", "sync.begin", "sync.items", "sync.end", "delta", "cmd", "cmd.ack", "cmd.result",
            "stream.open", "stream.opened", "stream.credit", "stream.resize", "stream.size", "stream.close",
            "stream.closed", "ping", "pong", "error", "bye",
        ])
    }

    @Test("a known message has the bytes of the specification")
    func exactBytes() {
        #expect(String(decoding: ControlMessage.pong(n: 412, head: 1852).payload(), as: UTF8.self)
            == "{\"head\":1852,\"n\":412,\"t\":\"pong\"}")
        #expect(hex(ControlMessage.ping(n: 1).encodedFrame()) == "0000001201" + hex(Array("{\"n\":1,\"t\":\"ping\"}".utf8)))
    }

    @Test("the decoder ignores an unknown field")
    func unknownFields() throws {
        let text = "{\"t\":\"pong\",\"n\":1,\"head\":2,\"load\":0.5,\"extra\":{\"a\":[1,2]}}"
        #expect(try ControlMessage.decode(payload: Array(text.utf8)) == .pong(n: 1, head: 2))
        let hello = "{\"t\":\"hello\",\"proto\":{\"min\":1,\"max\":4,\"x\":1},\"features\":[\"new.flag\"],"
            + "\"client\":{\"instance\":\"i\",\"build\":7},\"resume\":null,\"later\":true}"
        let decoded = try ControlMessage.decode(payload: Array(hello.utf8))
        #expect(decoded == .hello(
            Hello(proto: ProtoRange(min: 1, max: 4), features: ["new.flag"],
                  client: ClientInfo(name: "", version: "", instance: "i"), resume: nil)))
    }

    @Test("an unknown enum string decodes to unrecognized and keeps its text")
    func unknownEnumValues() throws {
        let bye = try ControlMessage.decode(payload: Array("{\"t\":\"bye\",\"code\":\"moved\"}".utf8))
        #expect(bye == .bye(Bye(code: .unrecognized("moved"))))
        #expect(bye.payload() == Array("{\"code\":\"moved\",\"msg\":\"\",\"t\":\"bye\"}".utf8))
        let begin = try ControlMessage.decode(payload: Array("{\"t\":\"sync.begin\",\"mode\":\"patch\",\"epoch\":\"e\",\"head\":1}".utf8))
        #expect(begin == .syncBegin(SyncBegin(mode: .unrecognized("patch"), epoch: "e", head: 1)))
        let result = try ControlMessage.decode(payload: Array("{\"t\":\"cmd.result\",\"id\":\"c\",\"status\":\"queued\"}".utf8))
        #expect(result == .cmdResult(CmdResult(id: "c", status: .unrecognized("queued"))))
        #expect(CommandStatus(wireValue: "queued").isRecognized == false)
        #expect(CommandStatus(wireValue: "ok").isRecognized)
    }

    @Test("an unknown message type decodes to unrecognized")
    func unknownType() throws {
        let text = "{\"n\":1,\"t\":\"telemetry\"}"
        let message = try ControlMessage.decode(payload: Array(text.utf8))
        #expect(message == .unrecognized(type: "telemetry", body: ["t": "telemetry", "n": 1]))
        #expect(message.payload() == Array(text.utf8))
    }

    @Test("an unknown op kind decodes to unrecognized and keeps its seq")
    func unknownOp() throws {
        let text = "{\"ops\":[{\"op\":\"patch\",\"path\":\"/a\",\"seq\":5}],\"t\":\"delta\"}"
        let message = try ControlMessage.decode(payload: Array(text.utf8))
        guard case .delta(let ops) = message else {
            Issue.record("not a delta")
            return
        }
        #expect(ops.count == 1)
        #expect(ops[0].seq == 5)
        #expect(message.payload() == Array(text.utf8))
    }

    @Test("a payload that is not a JSON object with a field t is malformed", arguments: [
        "", "[]", "1", "{}", "{\"t\":1}", "{\"t\":null}", "{\"t\":\"ping\"", "not json",
    ])
    func malformed(text: String) {
        #expect { try ControlMessage.decode(payload: Array(text.utf8)) } throws: { error in
            if case .malformed = error as? ControlDecodeError { return true }
            return false
        }
    }

    @Test("a known message with a bad field is a bad message", arguments: [
        "{\"t\":\"ping\"}", "{\"t\":\"ping\",\"n\":-1}", "{\"t\":\"ping\",\"n\":\"1\"}", "{\"t\":\"pong\",\"n\":1}",
        "{\"t\":\"hello\",\"proto\":{\"min\":1,\"max\":1},\"client\":{}}", "{\"t\":\"hello\",\"client\":{\"instance\":\"i\"}}",
        "{\"t\":\"cmd\",\"id\":\"c\",\"epoch\":\"e\"}", "{\"t\":\"cmd\",\"id\":\"c\",\"epoch\":\"e\",\"action\":\"a\",\"args\":[]}",
        "{\"t\":\"stream.credit\",\"sid\":4294967296,\"bytes\":1}", "{\"t\":\"stream.credit\",\"sid\":1,\"bytes\":-5}",
        "{\"t\":\"delta\",\"ops\":[{\"op\":\"put\",\"seq\":1,\"kind\":\"agent\",\"id\":\"a\"}]}",
        "{\"t\":\"delta\",\"ops\":[{\"op\":\"new\"}]}", "{\"t\":\"delta\",\"ops\":{}}", "{\"t\":\"delta\"}",
        "{\"t\":\"sync.begin\",\"mode\":\"delta\",\"epoch\":\"e\"}", "{\"t\":\"stream.open\",\"sid\":1,\"kind\":\"term\",\"window\":1}",
        "{\"t\":\"welcome\",\"proto\":1,\"daemon\":{\"machine_id\":\"m\",\"epoch\":\"e\"},\"limits\":{}}",
    ])
    func badMessage(text: String) {
        #expect { try ControlMessage.decode(payload: Array(text.utf8)) } throws: { error in
            if case .badMessage = error as? ControlDecodeError { return true }
            return false
        }
    }

    @Test("null means the same as an absent field")
    func nullIsAbsent() throws {
        let text = "{\"t\":\"cmd.result\",\"id\":\"c\",\"status\":\"ok\",\"code\":null,\"detail\":null,\"at_seq\":null}"
        #expect(try ControlMessage.decode(payload: Array(text.utf8)) == .cmdResult(CmdResult(id: "c", status: .ok)))
    }
}

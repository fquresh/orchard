import OrchCore
import Testing

/// A hand-made client. It sends bytes to a hub and decodes what the hub sends.
struct RawPeer {
    var hub: ServerHub
    let id: ConnectionID
    var effects: [ServerHub.Effect] = []
    /// Each byte that the hub gave for the socket, with the last bytes of a close.
    var raw: [UInt8] = []
    var closed = false
    private var decoder = FrameDecoder(expectPreface: true, maxControlPayload: 1 << 24, maxStreamPayload: 1 << 24)
    private var decoded = 0

    init(hub: ServerHub? = nil, verdict: ServerHub.Verdict = .allow, now: Instant = .zero) throws {
        var hub = hub ?? ServerHub(configuration: SimWorld.hubConfiguration(epoch: "epoch-1", limits: .standard, timing: .standard))
        let accepted = hub.accept(peer: .unix, verdict: verdict, now: now)
        self.id = try #require(accepted)
        self.hub = hub
    }

    static func hello(
        proto: ProtoRange = .current, features: [String] = OrchProtocol.Feature.all, instance: String = "app-raw",
        resume: SyncCursor? = nil
    ) -> [UInt8] {
        let client = ClientInfo(name: "raw", version: "0.1.0", instance: instance)
        return ControlMessage.hello(Hello(proto: proto, features: features, client: client, resume: resume)).encodedFrame()
    }

    /// A peer after `welcome`, with the bytes of the handshake removed.
    static func open(features: [String] = OrchProtocol.Feature.all) throws -> RawPeer {
        var peer = try RawPeer()
        peer.send(OrchProtocol.preface + hello(features: features))
        _ = try peer.messages()
        peer.raw = []
        return peer
    }

    mutating func send(_ bytes: [UInt8], now: Instant = .zero) {
        handle(hub.receive(bytes, from: id, now: now))
        drain()
    }

    mutating func send(_ message: ControlMessage, now: Instant = .zero) {
        send(message.encodedFrame(), now: now)
    }

    mutating func handle(_ new: [ServerHub.Effect]) {
        for effect in new {
            if case .close(let conn, let lastBytes) = effect, conn == id {
                raw.append(contentsOf: lastBytes)
                decoder.append(lastBytes)
                closed = true
            }
        }
        effects.append(contentsOf: new)
    }

    mutating func drain() {
        while !closed {
            let out = hub.nextOutbound(id)
            handle(out.effects)
            guard let bytes = out.bytes else { break }
            raw.append(contentsOf: bytes)
            decoder.append(bytes)
        }
    }

    /// The frames that arrived since the last call.
    mutating func frames() throws -> [Frame] {
        var frames: [Frame] = []
        while let frame = try decoder.next() { frames.append(frame) }
        return frames
    }

    /// The control messages that arrived since the last call. A stream frame is a test failure.
    mutating func messages() throws -> [ControlMessage] {
        try frames().map { frame in
            #expect(frame.kind == .control)
            return try ControlMessage.decode(payload: frame.payload)
        }
    }

    /// A control frame with an unknown message type and a payload of exactly `size` bytes.
    static func padFrame(size: Int) -> [UInt8] {
        let head = Array(#"{"t":"x.pad","pad":""#.utf8)
        let tail = Array(#""}"#.utf8)
        let payload = head + [UInt8](repeating: 0x61, count: size - head.count - tail.count) + tail
        return Frame(kind: .control, payload: payload).encoded()
    }
}

@Suite("Handshake and protocol rules")
struct HandshakeTests {
    private let byeProtocolError: (ControlMessage) -> Bool = {
        if case .bye(let bye) = $0 { return bye.code == .protocolError }
        return false
    }

    @Test("the daemon answers the preface with the preface, and hello with welcome and the sync")
    func handshake() throws {
        var peer = try RawPeer()
        peer.send(OrchProtocol.preface)
        #expect(peer.raw == OrchProtocol.preface)
        #expect(peer.hub.pendingHandshakeCount == 1)
        peer.send(RawPeer.hello(proto: ProtoRange(min: 1, max: 5), features: ["sync.delta", "x.future", "sync.delta"]))
        let messages = try peer.messages()
        #expect(messages.count == 3)
        guard case .welcome(let welcome) = messages.first else {
            Issue.record("no welcome: \(messages)")
            return
        }
        #expect(welcome.proto == 1)
        #expect(welcome.features == ["sync.delta"])
        #expect(welcome.daemon.epoch == "epoch-1")
        #expect(welcome.peer == .unix)
        #expect(welcome.limits.pingMs == 5_000)
        #expect(welcome.limits.deadMs == 15_000)
        #expect(welcome.limits.maxControl == 1_048_576)
        #expect(welcome.limits.maxChunk == 16_384)
        #expect(welcome.limits.window == 65_536)
        #expect(welcome.limits.maxStreams == 4)
        #expect(welcome.limits.cmdMaxAgeMs == 30_000)
        #expect(messages[1].type == "sync.begin")
        #expect(messages[2].type == "sync.end")
        #expect(peer.hub.clientCount == 1)
        #expect(peer.hub.pendingHandshakeCount == 0)
        #expect(!peer.closed)
    }

    @Test("the handshake works with a split at each byte boundary")
    func handshakeSplit() throws {
        let bytes = OrchProtocol.preface + RawPeer.hello() + ControlMessage.ping(n: 7).encodedFrame()
        for cut in 1..<bytes.count {
            var peer = try RawPeer()
            peer.send(Array(bytes[..<cut]))
            peer.send(Array(bytes[cut...]))
            let messages = try peer.messages()
            #expect(messages.map(\.type) == ["welcome", "sync.begin", "sync.end", "pong"], "cut at \(cut)")
            #expect(!peer.closed)
        }
    }

    @Test("a wrong preface closes the connection with no reply", arguments: ["GET / HTTP/1.1\r\nHost: x\r\n\r\n", "G", "ORCH\u{0}\u{2}\r\n", "SSH-2.0-x\r\n"])
    func wrongPreface(text: String) throws {
        var peer = try RawPeer()
        peer.send(Array(text.utf8))
        #expect(peer.closed)
        #expect(peer.raw.isEmpty)
        #expect(peer.effects.contains(.close(peer.id, lastBytes: [])))
        #expect(peer.hub.pendingHandshakeCount == 0)
        // Later bytes of the peer change nothing.
        #expect({ peer.hub.receive(OrchProtocol.preface, from: peer.id, now: .zero) }().isEmpty)
    }

    @Test("an unknown frame kind gives bye with protocol_error and a close")
    func unknownFrameKind() throws {
        // Length 1, kind 7, one payload byte.
        let bad: [UInt8] = [0, 0, 0, 1, 0x07, 0x00]
        var open = try RawPeer.open()
        open.send(bad)
        #expect(open.closed)
        let messages = try open.messages()
        #expect(messages.count == 1)
        #expect(messages.allSatisfy(byeProtocolError))
        #expect(open.hub.clientCount == 0)
        let named = open.effects.contains {
            if case .log(let text) = $0 { return text.contains("unknownKind(7)") }
            return false
        }
        #expect(named)

        // Before hello, the answer to the preface goes first.
        var early = try RawPeer()
        early.send(OrchProtocol.preface + bad)
        #expect(early.closed)
        #expect(early.raw.starts(with: OrchProtocol.preface))
        #expect(try { try early.messages() }().allSatisfy(byeProtocolError))
    }

    @Test("each frame limit: 16,384 before welcome, 1,048,576 after, 16 + 16,384 for a stream frame")
    func limits() throws {
        // Before welcome: a control frame above 16,384 bytes. The length field alone is enough.
        var early = try RawPeer()
        early.send(OrchProtocol.preface + [0x00, 0x00, 0x40, 0x01, FrameKind.control.rawValue])
        #expect(early.closed)
        #expect(try { try early.messages() }().allSatisfy(byeProtocolError))

        // Before welcome: a stream frame.
        var stream = try RawPeer()
        let input = StreamFrame(header: StreamFrameHeader(type: .input, sid: 1, offset: 0), bytes: [1])
        stream.send(OrchProtocol.preface + input.encoded())
        #expect(stream.closed)
        #expect(try { try stream.messages() }().allSatisfy(byeProtocolError))

        // After welcome: exactly 1,048,576 bytes are legal.
        var open = try RawPeer.open()
        open.send(RawPeer.padFrame(size: 1_048_576))
        #expect(!open.closed)
        open.send([0x00, 0x10, 0x00, 0x01, FrameKind.control.rawValue])
        #expect(open.closed)
        #expect(try { try open.messages() }().allSatisfy(byeProtocolError))

        // After welcome: a stream payload of 16 + 16,384 bytes is legal, one more byte is not.
        var chunk = try RawPeer.open()
        let full = StreamFrame(header: StreamFrameHeader(type: .input, sid: 9, offset: 0), bytes: [UInt8](repeating: 1, count: 16_384))
        chunk.send(full.encoded())
        #expect(!chunk.closed)
        let over = StreamFrame(header: StreamFrameHeader(type: .input, sid: 9, offset: 0), bytes: [UInt8](repeating: 1, count: 16_385))
        chunk.send(over.encoded())
        #expect(chunk.closed)
    }

    @Test("a hello with no common protocol version gets reject with version and the range of the daemon")
    func versionReject() throws {
        for range in [ProtoRange(min: 2, max: 3), ProtoRange(min: 0, max: 0), ProtoRange(min: 3, max: 2)] {
            var peer = try RawPeer()
            peer.send(OrchProtocol.preface + RawPeer.hello(proto: range))
            #expect(peer.closed)
            let messages = try peer.messages()
            guard case .reject(let reject) = messages.first, messages.count == 1 else {
                Issue.record("no reject for \(range): \(messages)")
                continue
            }
            #expect(reject.code == .version)
            #expect(reject.proto == ProtoRange(min: 1, max: 1))
            #expect(peer.hub.clientCount == 0)
        }
    }

    @Test("the decision of the authorizer arrives as reject after hello")
    func verdicts() throws {
        var denied = try RawPeer(verdict: .deny(node: "laptop", msg: "this node has no access"))
        denied.send(OrchProtocol.preface + RawPeer.hello())
        #expect(denied.closed)
        #expect(try { try denied.messages() }() == [.reject(Reject(code: .forbidden, msg: "this node has no access", node: "laptop"))])

        var early = try RawPeer(verdict: .notReady(msg: "the daemon starts"))
        early.send(OrchProtocol.preface + RawPeer.hello())
        #expect(early.closed)
        #expect(try { try early.messages() }() == [.reject(Reject(code: .notReady, msg: "the daemon starts"))])
    }

    @Test("silent denied peers take no handshake slot of an allowed peer, and they end after the short timeout")
    func deniedPeersTakeNoSlot() throws {
        var hub = ServerHub(configuration: SimWorld.hubConfiguration(epoch: "epoch-1", limits: .standard, timing: .standard))
        let deny = ServerHub.Verdict.deny(node: "stranger", msg: "this node has no access")
        var denied: [ConnectionID] = []
        for _ in 0..<20 {
            if let id = hub.accept(peer: .unix, verdict: deny, now: .zero) { denied.append(id) }
        }
        #expect(denied.count == Limits.standard.maxDeniedHandshakes)
        // Each slot of an allowed peer is still free.
        var allowed: [ConnectionID] = []
        for _ in 0..<20 {
            if let id = hub.accept(peer: .unix, now: .zero) { allowed.append(id) }
        }
        #expect(allowed.count == Limits.standard.maxPendingHandshakes)
        // The denied peers end at the short timeout with no bytes. The allowed peers stay.
        #expect(hub.nextDeadline == Instant(milliseconds: Timing.standard.deniedHandshakeTimeout))
        let effects = hub.tick(now: Instant(milliseconds: Timing.standard.deniedHandshakeTimeout))
        let closed = effects.compactMap { effect -> ConnectionID? in
            if case .close(let id, let lastBytes) = effect, lastBytes.isEmpty { return id }
            return nil
        }
        #expect(Set(closed) == Set(denied))
        #expect(hub.pendingHandshakeCount == Limits.standard.maxPendingHandshakes)
        #expect({ hub.accept(peer: .unix, verdict: deny, now: Instant(milliseconds: 1_000)) }() != nil)

        // A denied peer that sends hello in time still gets reject with forbidden and its node.
        var peer = try RawPeer(verdict: deny)
        peer.send(OrchProtocol.preface + RawPeer.hello(), now: Instant(milliseconds: 999))
        #expect(try { try peer.messages() }() == [.reject(Reject(code: .forbidden, msg: "this node has no access", node: "stranger"))])
    }

    @Test("a first message that is not hello, and a bad client instance, end with protocol_error")
    func badHello() throws {
        var ping = try RawPeer()
        ping.send(OrchProtocol.preface + ControlMessage.ping(n: 1).encodedFrame())
        #expect(ping.closed)
        #expect(try { try ping.messages() }().allSatisfy(byeProtocolError))

        for instance in ["", String(repeating: "a", count: 129)] {
            var peer = try RawPeer()
            peer.send(OrchProtocol.preface + RawPeer.hello(instance: instance))
            #expect(peer.closed)
            #expect(try { try peer.messages() }().allSatisfy(byeProtocolError))
            #expect(peer.hub.clientCount == 0)
        }

        // A hello with a field of the wrong type.
        var field = try RawPeer()
        field.send(OrchProtocol.preface + Frame(kind: .control, payload: Array(#"{"t":"hello","proto":7}"#.utf8)).encoded())
        #expect(field.closed)
        #expect(try { try field.messages() }().allSatisfy(byeProtocolError))

        // A client that leaves before hello gets no bytes.
        var bye = try RawPeer()
        bye.send(OrchProtocol.preface + ControlMessage.bye(Bye(code: .sleep)).encodedFrame())
        #expect(bye.closed)
        #expect(bye.raw == OrchProtocol.preface)
    }

    @Test("after welcome: bad JSON closes; a bad field and a daemon message type give error bad_message; an unknown type is ignored")
    func messageFaults() throws {
        var peer = try RawPeer.open()
        peer.send(Frame(kind: .control, payload: Array(#"{"t":"ping"}"#.utf8)).encoded())
        peer.send(ControlMessage.pong(n: 1, head: 0).encodedFrame())
        peer.send(Frame(kind: .control, payload: Array(#"{"t":"x.future","value":1}"#.utf8)).encoded())
        peer.send(Frame(kind: .control, payload: Array(#"{"t":"x.future","value":2}"#.utf8)).encoded())
        #expect(!peer.closed)
        let messages = try peer.messages()
        #expect(messages.count == 2)
        for message in messages {
            guard case .error(let error) = message else {
                Issue.record("not an error message: \(message)")
                continue
            }
            #expect(error.code == .badMessage)
        }
        let logs = peer.effects.filter {
            if case .log(let text) = $0 { return text.contains("x.future") }
            return false
        }
        #expect(logs.count == 1)

        peer.send(Frame(kind: .control, payload: Array(#"{"t":"ping","n":1"#.utf8)).encoded())
        #expect(peer.closed)
        #expect(try { try peer.messages() }().allSatisfy(byeProtocolError))

        var noType = try RawPeer.open()
        noType.send(Frame(kind: .control, payload: Array(#"{"n":1}"#.utf8)).encoded())
        #expect(noType.closed)
    }

    @Test("unknown type names: the session keeps 64 bytes of each name, and the log text stays short")
    func unknownTypeBound() throws {
        var peer = try RawPeer.open()
        // 80 distinct names of 100,000 bytes each. Before the bound, each name stayed whole in the session and in a log.
        for index in 0..<80 {
            let name = "x." + String(repeating: "a", count: 100_000) + "\(index)"
            peer.send(Frame(kind: .control, payload: Array(#"{"t":"\#(name)"}"#.utf8)).encoded())
        }
        #expect(!peer.closed)
        let logs = peer.effects.compactMap { effect -> String? in
            if case .log(let text) = effect, text.contains("unknown type") { return text }
            return nil
        }
        // The first 64 bytes of each name are the same, so the session reports one name.
        #expect(logs.count == 1)
        #expect(logs.allSatisfy { $0.utf8.count < 200 })

        // Short names: at most 64 names, each one time.
        var short = try RawPeer.open()
        for index in 0..<100 { short.send(Frame(kind: .control, payload: Array(#"{"t":"x.\#(index)"}"#.utf8)).encoded()) }
        short.send(Frame(kind: .control, payload: Array(#"{"t":"x.1"}"#.utf8)).encoded())
        let shortLogs = short.effects.filter {
            if case .log(let text) = $0 { return text.contains("unknown type") }
            return false
        }
        #expect(shortLogs.count == 64)
    }

    @Test("peer text in a log effect is escaped and cut: no new line, no escape byte, no bidi mark")
    func logEscapesPeerText() throws {
        var unknown = try RawPeer.open()
        unknown.send(Frame(kind: .control, payload: Array(#"{"t":"x.evil\nFORGED \u001b[2K\u202e"}"#.utf8)).encoded())
        var bye = try RawPeer.open()
        bye.send(Frame(kind: .control, payload: Array(#"{"t":"bye","code":"evil\nFORGED LINE\u001b[2K"}"#.utf8)).encoded())
        #expect(bye.closed)
        var early = try RawPeer()
        early.send(OrchProtocol.preface + Frame(kind: .control, payload: Array(#"{"t":"x.\r\nFORGED"}"#.utf8)).encoded())
        #expect(early.closed)
        let peerLogs = [unknown, bye, early].flatMap { peer in
            peer.effects.compactMap { effect -> String? in
                if case .log(let text) = effect { return text }
                return nil
            }
        }
        #expect(peerLogs.count == 3)
        for text in peerLogs {
            #expect(text.contains("FORGED"))
            #expect(!text.unicodeScalars.contains { $0.properties.generalCategory == .control })
            #expect(!text.unicodeScalars.contains { $0.properties.generalCategory == .format })
        }
        #expect(peerLogs[1].contains(#"evil\u{A}FORGED LINE\u{1B}[2K"#))
    }

    @Test("the client keeps 64 bytes of each unknown type name, and escapes daemon text in its log effects")
    func clientBoundsDaemonText() {
        let config = ClientSession.Configuration(client: ClientInfo(name: "test-app", version: "0.1.0", instance: "app-0"), seed: 1)
        var session = ClientSession(configuration: config, now: .zero)
        _ = session.start(now: .zero)
        _ = session.connected(link: 1, now: .zero)
        _ = session.nextOutbound(link: 1, now: .zero)
        var effects = session.receive(
            OrchProtocol.preface + ControlMessage.welcome(sampleWelcome()).encodedFrame()
                + ControlMessage.syncBegin(SyncBegin(mode: .snapshot, epoch: "epoch-1", head: 0)).encodedFrame()
                + ControlMessage.syncEnd(SyncEnd(head: 0, eventsLost: false)).encodedFrame(),
            link: 1, now: .zero)
        #expect(session.status.state == .live)
        for index in 0..<80 {
            let name = "x." + String(repeating: "a", count: 100_000) + "\(index)"
            effects += session.receive(Frame(kind: .control, payload: Array(#"{"t":"\#(name)"}"#.utf8)).encoded(), link: 1, now: .zero)
        }
        effects += session.receive(
            ControlMessage.error(ErrorMessage(code: .badMessage, msg: "evil\nFORGED \u{1B}[2K\u{202E}")).encodedFrame(), link: 1,
            now: .zero)
        let logs = effects.compactMap { effect -> String? in
            if case .log(let text) = effect { return text }
            return nil
        }
        #expect(logs.filter { $0.contains("unknown type") }.count == 1)
        #expect(logs.allSatisfy { $0.utf8.count < 200 })
        #expect(logs.contains { $0.contains("FORGED") })
        for text in logs {
            #expect(!text.unicodeScalars.contains { $0.properties.generalCategory == .control })
            #expect(!text.unicodeScalars.contains { $0.properties.generalCategory == .format })
        }
    }

    @Test("a stream frame of the type DATA or SNAPSHOT, or with a bad header, is a protocol error")
    func clientStreamFrames() throws {
        for type in [StreamFrameType.data, .snapshot] {
            var peer = try RawPeer.open()
            peer.send(StreamFrame(header: StreamFrameHeader(type: type, sid: 1, offset: 0), bytes: [1]).encoded())
            #expect(peer.closed)
            #expect(try { try peer.messages() }().allSatisfy(byeProtocolError))
        }
        var header = try RawPeer.open()
        var payload = StreamFrame(header: StreamFrameHeader(type: .input, sid: 1, offset: 0), bytes: [1]).payload()
        payload[0] = 9
        header.send(Frame(kind: .stream, payload: payload).encoded())
        #expect(header.closed)
        var short = try RawPeer.open()
        short.send(Frame(kind: .stream, payload: [3, 0, 0]).encoded())
        #expect(short.closed)
    }

    @Test("ping gets pong with the head of the store")
    func ping() throws {
        var peer = try RawPeer.open()
        peer.handle(peer.hub.publish([.put(agentKey("a1"), data: ["name": "auth-fixes"])], now: .zero).effects)
        peer.send(.ping(n: 41))
        let messages = try peer.messages()
        #expect(messages.map(\.type) == ["delta", "pong"])
        #expect(messages.last == .pong(n: 41, head: 1))
    }

    @Test("client 5 gets reject with busy, and connects when a place is free")
    func busy() {
        let world = SimWorld(clients: 5)
        for index in 0..<4 { world.start(index) }
        world.settle()
        #expect(world.hub.clientCount == 4)
        world.start(4)
        world.settle()
        #expect(world.clients[4].state == .backoff)
        #expect(world.clients[4].session.status.lastEnd == .rejected(Reject(code: .busy, msg: "the daemon already has 4 clients")))
        #expect(world.hub.clientCount == 4)
        #expect((0..<4).allSatisfy { world.clients[$0].state == .live })
        // After a reject the client uses the slow cadence.
        world.run(for: 30_000)
        world.stop(0)
        world.run(for: 29_999)
        #expect(world.clients[4].state == .backoff)
        world.run(for: 1)
        #expect(world.clients[4].state == .live)
    }

    @Test("a new connection of the same client instance replaces the old one, and the old one does not fight")
    func replaced() {
        let world = SimWorld()
        world.start()
        world.settle()
        let second = world.addClient(instance: "app-0")
        world.start(second)
        world.settle()
        #expect(world.clients[second].state == .live)
        #expect(world.hub.clientCount == 1)
        #expect(world.clients[0].state == .backoff)
        #expect(world.clients[0].session.status.lastEnd == .bye(Bye(code: .replaced)))
        let wait = world.lastBackoff(0)
        #expect((wait?.nextDialAt ?? world.now) - (wait?.since ?? world.now) == 60_000)
        world.run(for: 59_000)
        #expect(world.clients[second].state == .live)
        #expect(world.clients[second].connects == 1)
    }

    @Test("a connection of another peer with the same client instance gets reject, and takes no result and no stream")
    func instanceOfAnotherPeer() throws {
        var hub = ServerHub(configuration: SimWorld.hubConfiguration(epoch: "epoch-1", limits: .standard, timing: .standard))
        let nodeA = PeerInfo(node: "node-a", via: .tailnet)
        let nodeB = PeerInfo(node: "node-b", via: .tailnet)
        var decoders: [ConnectionID: FrameDecoder] = [:]
        var closed: Set<ConnectionID> = []
        var effects: [ServerHub.Effect] = []
        func note(_ new: [ServerHub.Effect]) {
            for effect in new {
                if case .close(let id, let lastBytes) = effect {
                    decoders[id]?.append(lastBytes)
                    closed.insert(id)
                }
            }
            effects += new
        }
        func connect(_ peer: PeerInfo, now: Instant) throws -> ConnectionID {
            let accepted = hub.accept(peer: peer, now: now)
            let id = try #require(accepted)
            decoders[id] = FrameDecoder(expectPreface: true, maxControlPayload: 1 << 24, maxStreamPayload: 1 << 24)
            note(hub.receive(OrchProtocol.preface + RawPeer.hello(instance: "app-x"), from: id, now: now))
            _ = try messages(id)
            return id
        }
        func messages(_ id: ConnectionID) throws -> [ControlMessage] {
            while !closed.contains(id) {
                let out = hub.nextOutbound(id)
                note(out.effects)
                guard let bytes = out.bytes else { break }
                decoders[id]?.append(bytes)
            }
            var out: [ControlMessage] = []
            while let frame = try decoders[id]?.next() {
                if frame.kind == .control { out.append(try ControlMessage.decode(payload: frame.payload)) }
            }
            return out
        }

        // A sends a command and opens a stream.
        let a = try connect(nodeA, now: .zero)
        note(hub.receive(ControlMessage.cmd(Cmd(id: "k1", epoch: "epoch-1", ageMs: 0, target: nil, action: CommandAction.agentSeen)).encodedFrame(), from: a, now: .zero))
        let open = StreamOpen(sid: 1, kind: .term, target: agentKey("auth-fixes"), cols: 80, rows: 24, window: 65_536, mode: .readWrite)
        note(hub.receive(ControlMessage.streamOpen(open).encodedFrame(), from: a, now: .zero))
        let name = try #require(effects.compactMap { effect -> String? in
            if case .openStream(let request) = effect { return request.stream }
            return nil
        }.first)
        note(hub.streamOpenResult(stream: name, result: .opened(cols: 80, rows: 24, snapshot: .none), now: .zero))
        _ = try messages(a)

        // B claims the instance of A while A is live: B gets reject, and A stays.
        let acceptedB = hub.accept(peer: nodeB, now: .zero)
        let b = try #require(acceptedB)
        decoders[b] = FrameDecoder(expectPreface: true, maxControlPayload: 1 << 24, maxStreamPayload: 1 << 24)
        note(hub.receive(OrchProtocol.preface + RawPeer.hello(instance: "app-x"), from: b, now: .zero))
        #expect(closed.contains(b))
        #expect(try messages(b) == [.reject(Reject(code: .forbidden, msg: "the client instance is in use by another peer"))])
        #expect(!closed.contains(a))
        #expect(hub.clientCount == 1)
        note(hub.finishCommand(id: "k1", reply: CommandReply(status: .ok, detail: ["secret": "result of A"]), now: .zero))
        #expect(try messages(a).contains { $0.type == "cmd.result" })

        // A leaves. C of node B with the same instance connects, but it cannot resume the stream of A.
        note(hub.connectionClosed(a, now: .zero))
        let c = try connect(nodeB, now: Instant(milliseconds: 10))
        let resume = StreamOpen(
            sid: 1, kind: .term, target: agentKey("auth-fixes"), cols: 80, rows: 24, window: 65_536, mode: .readWrite,
            resume: StreamResume(stream: name, offset: 0))
        effects = []
        note(hub.receive(ControlMessage.streamOpen(resume).encodedFrame(), from: c, now: Instant(milliseconds: 10)))
        let opened = try messages(c).compactMap { message -> StreamOpened? in
            if case .streamOpened(let value) = message { return value }
            return nil
        }
        #expect(opened.isEmpty)
        #expect(effects.contains { effect in
            if case .openStream(let request) = effect { return request.stream != name }
            return false
        })
        // A of node A comes back and resumes its own stream.
        note(hub.connectionClosed(c, now: Instant(milliseconds: 20)))
        let back = try connect(nodeA, now: Instant(milliseconds: 20))
        note(hub.receive(ControlMessage.streamOpen(resume).encodedFrame(), from: back, now: Instant(milliseconds: 20)))
        let resumed = try messages(back).compactMap { message -> StreamOpened? in
            if case .streamOpened(let value) = message { return value }
            return nil
        }
        #expect(resumed.map(\.stream) == [name])
    }

    @Test("the daemon holds 16 connections with no welcome at most, and none after shutdown")
    func pendingLimit() {
        var hub = ServerHub(configuration: SimWorld.hubConfiguration(epoch: "epoch-1", limits: .standard, timing: .standard))
        var ids: [ConnectionID] = []
        for _ in 0..<16 {
            if let id = hub.accept(peer: .unix, now: .zero) { ids.append(id) }
        }
        #expect(ids.count == 16)
        #expect(Set(ids).count == 16)
        #expect({ hub.accept(peer: .unix, now: .zero) }() == nil)
        #expect({ hub.connectionClosed(ids[0], now: .zero) }().isEmpty)
        #expect({ hub.accept(peer: .unix, now: .zero) }() != nil)
        // Each one ends at the handshake timeout, with no bytes.
        let effects = hub.tick(now: Instant(milliseconds: 5_000))
        let closes = effects.filter {
            if case .close(_, let lastBytes) = $0 { return lastBytes.isEmpty }
            return false
        }
        #expect(closes.count == 16)
        #expect(hub.pendingHandshakeCount == 0)
        _ = hub.shutdown(now: Instant(milliseconds: 5_000))
        #expect({ hub.accept(peer: .unix, now: Instant(milliseconds: 5_000)) }() == nil)
    }

    @Test("the client ends the link when the peer is not an orch daemon")
    func clientChecksDaemon() {
        func session() -> ClientSession {
            let config = ClientSession.Configuration(client: ClientInfo(name: "test-app", version: "0.1.0", instance: "app-0"), seed: 1)
            var session = ClientSession(configuration: config, now: .zero)
            _ = session.start(now: .zero)
            _ = session.connected(link: 1, now: .zero)
            _ = session.nextOutbound(link: 1, now: .zero)
            return session
        }
        func ended(_ effects: [ClientSession.Effect]) -> Bool {
            effects.contains {
                if case .closeLink(link: 1, _) = $0 { return true }
                return false
            }
        }
        var http = session()
        #expect(ended({ http.receive(Array("HTTP/1.1 400 Bad Request\r\n\r\n".utf8), link: 1, now: .zero) }()))
        #expect(http.status.state == .backoff)
        if case .protocolError = http.status.lastEnd {} else { Issue.record("wrong end: \(String(describing: http.status.lastEnd))") }

        var version = session()
        var welcome = sampleWelcome()
        welcome.proto = 2
        #expect(ended({ version.receive(OrchProtocol.preface + ControlMessage.welcome(welcome).encodedFrame(), link: 1, now: .zero) }()))

        var early = session()
        #expect(ended({ early.receive(OrchProtocol.preface + ControlMessage.delta([]).encodedFrame(), link: 1, now: .zero) }()))

        var wrongSide = session()
        let bytes = OrchProtocol.preface + ControlMessage.welcome(sampleWelcome()).encodedFrame() + ControlMessage.ping(n: 1).encodedFrame()
        #expect(ended({ wrongSide.receive(bytes, link: 1, now: .zero) }()))

        // A gap in the delta: the client drops its cursor, so the next link takes a snapshot.
        var gap = session()
        let begin = SyncBegin(mode: .snapshot, epoch: "epoch-1", head: 0)
        let ok = OrchProtocol.preface + ControlMessage.welcome(sampleWelcome()).encodedFrame()
            + ControlMessage.syncBegin(begin).encodedFrame()
            + ControlMessage.syncEnd(SyncEnd(head: 0, eventsLost: true)).encodedFrame()
        #expect(!ended({ gap.receive(ok, link: 1, now: .zero) }()))
        #expect(gap.status.state == .live)
        #expect(gap.replica.cursor != nil)
        let op = Op.put(seq: 5, key: agentKey("a1"), data: ["name": "auth-fixes"])
        #expect(ended({ gap.receive(ControlMessage.delta([op]).encodedFrame(), link: 1, now: .zero) }()))
        #expect(gap.replica.cursor == nil)
    }
}

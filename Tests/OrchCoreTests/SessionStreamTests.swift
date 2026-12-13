import OrchCore
import Testing

/// Byte streams through both sessions, the hub and simulated wires.
@Suite("Streams through the sessions")
struct SessionStreamTests {
    private func term(_ mode: StreamMode = .readWrite, window: Int = 65_536) -> StreamRequest {
        StreamRequest(kind: .term, target: agentKey("auth-fixes"), cols: 120, rows: 40, mode: mode, window: window)
    }

    private func liveWorld(limits: Limits = .standard) -> SimWorld {
        let world = SimWorld(limits: limits)
        world.start()
        world.settle()
        return world
    }

    @Test("a stream opens with a snapshot, then output arrives with continuous offsets")
    func openAndOutput() {
        let world = liveWorld()
        var requests: [ServerHub.StreamOpenRequest] = []
        world.openPolicy = {
            requests.append($0)
            return .opened(cols: 118, rows: 40, snapshot: .screen)
        }
        let handle = world.openStream(term())
        world.settle()
        #expect(requests.count == 1)
        #expect(requests.first?.stream == "s-epoch-1-1")
        #expect(requests.first?.kind == .term)
        #expect(requests.first?.target == agentKey("auth-fixes"))
        #expect(requests.first?.cols == 120)
        #expect(requests.first?.mode == .readWrite)
        #expect(requests.first?.client.instance == "app-0")
        let view = world.clients[0].views[handle]
        let info = StreamInfo(stream: "s-epoch-1-1", resumed: false, cols: 118, rows: 40, snapshot: .screen)
        #expect(view?.events == [.opened(info), .reset, .output(world.snapshotBytes(offset: 0)), .snapshotComplete])
        world.emit(to: handle, count: 1_000)
        world.emit(to: handle, count: 50_000)
        world.settle()
        #expect(world.clients[0].views[handle]?.position == 51_000)
        #expect(world.clients[0].views[handle]?.contentFaults == 0)
        #expect(world.hub.streamCount == 1)
        #expect(world.clients[0].session.streamCount == 1)
    }

    @Test("a stream that the client opens before the link is live opens when the link is live")
    func openBeforeLive() {
        let world = SimWorld()
        let handle = world.openStream(term())
        #expect(world.clients[0].views[handle]?.events.isEmpty == true)
        world.start()
        world.settle()
        #expect(world.clients[0].views[handle]?.snapshots == 1)
    }

    @Test("the daemon sends one window at most while the view takes nothing")
    func creditStopsAtWindow() {
        let world = liveWorld()
        world.clients[0].autoConsume = false
        let handle = world.openStream(term())
        world.settle()
        world.emit(to: handle, count: 200_000)
        world.settle()
        #expect(world.clients[0].views[handle]?.bytesSeen == 65_536)
        // The view took less than half a window: no grant.
        world.consume(handle, 32_767)
        world.settle()
        #expect(world.clients[0].views[handle]?.bytesSeen == 65_536)
        world.consume(handle, 1)
        world.settle()
        #expect(world.clients[0].views[handle]?.bytesSeen == 65_536 + 32_768)
        #expect(world.clients[0].views[handle]?.contentFaults == 0)
        #expect(!world.clients[0].logs.contains { $0.contains("stream fault") })
    }

    @Test("a flood for a view that takes nothing ends in a new snapshot, and the daemon never waits")
    func floodGivesSnapshot() {
        let world = liveWorld()
        world.clients[0].autoConsume = false
        let handle = world.openStream(term())
        world.settle()
        let name = world.streamName(handle) ?? ""
        for _ in 0..<40 {
            world.emit(to: handle, count: 50_000)
            world.settle()
        }
        #expect(world.terminals[name]?.total == 2_000_000)
        #expect(world.clients[0].views[handle]?.bytesSeen == 65_536)
        #expect(world.terminals[name]?.snapshotsAsked == 1)
        // The view takes its bytes: the daemon gets credit and sends a new snapshot, then the newest output.
        world.consumeAll()
        world.settle()
        #expect(world.terminals[name]?.snapshotsAsked == 2)
        world.emit(to: handle, count: 1_000)
        world.consumeAll()
        world.settle()
        let view = world.clients[0].views[handle]
        #expect(view?.resets == 2)
        #expect(view?.position == 2_001_000)
        #expect(view?.contentFaults == 0)
        #expect(world.clients[0].state == .live)
        #expect(world.clients[0].connects == 1)
    }

    @Test("input arrives in order, and a link loss after input says that input can be lost")
    func input() {
        let world = liveWorld()
        let handle = world.openStream(term())
        #expect(!{ world.sendInput(handle, [1]) }())
        world.settle()
        let name = world.streamName(handle) ?? ""
        let text = (0..<40_000).map { UInt8(truncatingIfNeeded: $0) }
        #expect({ world.sendInput(handle, Array(text[..<10])) }())
        #expect({ world.sendInput(handle, Array(text[10...])) }())
        world.settle()
        #expect(world.terminals[name]?.input == text)
        // More than 65,536 bytes cannot wait. A long text goes through a command.
        #expect(!{ world.sendInput(handle, [UInt8](repeating: 1, count: 65_537)) }())
        world.run(for: 2_000)
        world.cutLink()
        world.settle()
        #expect(world.clients[0].views[handle]?.events.last == .interrupted(inputMayBeLost: false))
        #expect(!{ world.sendInput(handle, [1]) }())

        world.run(until: { world.clients[0].state == .live })
        world.settle()
        #expect({ world.sendInput(handle, [7, 8, 9]) }())
        world.settle()
        world.run(for: 1_999)
        world.cutLink()
        world.settle()
        #expect(world.clients[0].views[handle]?.events.last == .interrupted(inputMayBeLost: true))
        // The client never sends input again after a link loss.
        world.run(until: { world.clients[0].state == .live })
        world.settle()
        #expect(world.terminals[name]?.input == text + [7, 8, 9])
    }

    @Test("a stream with the mode ro takes no input")
    func readOnly() throws {
        let world = liveWorld()
        let handle = world.openStream(term(.readOnly))
        world.settle()
        #expect(!{ world.sendInput(handle, [1]) }())

        // The daemon also drops input for a read-only stream of a client that sends it.
        var peer = try RawPeer.open()
        peer.openStream(sid: 1, mode: .readOnly)
        peer.send(StreamFrame(header: StreamFrameHeader(type: .input, sid: 1, offset: 0), bytes: [1, 2]).encoded())
        #expect(!peer.closed)
        #expect(!peer.effects.contains { effect in
            if case .streamInput = effect { return true }
            return false
        })
    }

    @Test("a resize goes to the provider, and the size in effect comes back")
    func resize() {
        let world = liveWorld()
        let handle = world.openStream(term())
        world.settle()
        let name = world.streamName(handle) ?? ""
        world.clients[0].session.resizeStream(handle, cols: 100, rows: 30)
        world.settle()
        #expect(world.terminals[name]?.cols == 100)
        #expect(world.terminals[name]?.rows == 30)
        #expect(world.clients[0].views[handle]?.events.last == .size(cols: 100, rows: 30))
    }

    @Test("a close of the client closes the stream at the provider")
    func close() {
        let world = liveWorld()
        let handle = world.openStream(term())
        world.settle()
        let name = world.streamName(handle) ?? ""
        let events = world.clients[0].views[handle]?.events.count
        world.clients[0].session.closeStream(handle)
        world.settle()
        #expect(world.closedStreams == [name])
        #expect(world.hub.streamCount == 0)
        #expect(world.clients[0].session.streamCount == 0)
        #expect(world.clients[0].views[handle]?.events.count == events)
        // Output for a closed stream changes nothing.
        world.emit(name, count: 100)
        world.settle()
        #expect(world.clients[0].state == .live)
    }

    @Test("a stream that the provider refuses ends with the code of the provider")
    func refused() {
        let world = liveWorld()
        world.openPolicy = { _ in .refused(.targetGone) }
        let handle = world.openStream(term())
        world.settle()
        #expect(world.clients[0].views[handle]?.events == [.closed(.targetGone)])
        #expect(world.clients[0].session.streamCount == 0)
        #expect(world.hub.streamCount == 0)
        #expect(world.closedStreams.isEmpty)
    }

    @Test("a client that closes before the provider answers leaves no open stream at the provider")
    func closeWhileOpening() {
        let world = liveWorld()
        world.openPolicy = { _ in nil }
        let handle = world.openStream(term())
        world.settle()
        #expect(world.pendingOpens.count == 1)
        world.clients[0].session.closeStream(handle)
        world.settle()
        #expect(world.hub.streamCount == 0)
        world.answerOpen(.opened(cols: 120, rows: 40, snapshot: .screen))
        world.settle()
        #expect(world.closedStreams == ["s-epoch-1-1"])
        #expect(world.hub.streamCount == 0)
    }

    @Test("when the provider ends a stream, stream.closed arrives after the last byte")
    func providerEnds() {
        let world = liveWorld()
        world.clients[0].autoConsume = false
        let handle = world.openStream(term())
        world.settle()
        let name = world.streamName(handle) ?? ""
        world.emit(to: handle, count: 100_000)
        world.endStream(name, code: .targetGone)
        world.settle()
        // The view holds one window. The rest waits in the daemon, and the close waits behind it.
        #expect(world.clients[0].views[handle]?.closed == nil)
        #expect(world.hub.streamCount == 1)
        world.consumeAll()
        world.settle()
        let view = world.clients[0].views[handle]
        #expect(view?.position == 100_000)
        #expect(view?.contentFaults == 0)
        #expect(view?.events.last == .closed(.targetGone))
        #expect(world.hub.streamCount == 0)
        #expect(world.clients[0].session.streamCount == 0)
    }

    @Test("when the provider ends a stream that waits for a new snapshot, stream.closed arrives at once")
    func providerEndsAfterDrop() {
        let world = liveWorld()
        world.clients[0].autoConsume = false
        let handle = world.openStream(term())
        world.settle()
        let name = world.streamName(handle) ?? ""
        // More output than the ring holds: the daemon drops the bytes that wait. A new snapshot needs credit.
        for _ in 0..<30 {
            world.emit(to: handle, count: 50_000)
            world.settle()
        }
        #expect(world.clients[0].views[handle]?.bytesSeen == 65_536)
        // The provider is gone, so no snapshot can come. The view must not wait for ever.
        world.endStream(name, code: .targetGone)
        world.settle()
        #expect(world.clients[0].views[handle]?.events.last == .closed(.targetGone))
        #expect(world.hub.streamCount == 0)
        #expect(world.clients[0].session.streamCount == 0)
        #expect(world.clients[0].state == .live)
    }

    @Test("after a link loss the stream resumes at the offset of the client, with no new snapshot")
    func resume() {
        let world = liveWorld()
        let handle = world.openStream(term())
        world.settle()
        let name = world.streamName(handle) ?? ""
        world.emit(to: handle, count: 5_000)
        world.settle()
        world.cutLink()
        world.settle()
        #expect(world.clients[0].views[handle]?.events.last == .interrupted(inputMayBeLost: false))
        // The daemon reads the terminal while the client is away.
        world.emit(name, count: 7_000)
        #expect(world.hub.streamCount == 1)
        world.run(until: { world.clients[0].state == .live })
        world.settle()
        let view = world.clients[0].views[handle]
        #expect(view?.info == StreamInfo(stream: name, resumed: true, cols: 120, rows: 40, snapshot: .screen))
        #expect(view?.position == 12_000)
        #expect(view?.contentFaults == 0)
        #expect(view?.resets == 1)
        #expect(world.terminals[name]?.snapshotsAsked == 1)
        #expect(world.closedStreams.isEmpty)
    }

    @Test("when the ring lost the offset of the client, the stream starts again with a snapshot")
    func resumeNotPossible() {
        var limits = Limits.standard
        limits.streamRing = 100_000
        let world = liveWorld(limits: limits)
        let handle = world.openStream(term())
        world.settle()
        let name = world.streamName(handle) ?? ""
        world.emit(to: handle, count: 5_000)
        world.settle()
        world.cutLink()
        world.settle()
        world.emit(name, count: 300_000)
        world.run(until: { world.clients[0].state == .live })
        world.settle()
        let view = world.clients[0].views[handle]
        #expect(view?.info?.resumed == false)
        #expect(view?.info?.stream == name)
        #expect(view?.resets == 2)
        #expect(view?.position == 305_000)
        #expect(view?.contentFaults == 0)
    }

    @Test("a stream with no client stays 30 s, then the daemon closes it")
    func linger() {
        let world = liveWorld()
        let handle = world.openStream(term())
        world.settle()
        let name = world.streamName(handle) ?? ""
        world.serverMode = .down
        world.cutLink()
        world.settle()
        world.run(for: 29_999)
        #expect(world.hub.streamCount == 1)
        #expect(world.closedStreams.isEmpty)
        world.run(for: 1)
        #expect(world.hub.streamCount == 0)
        #expect(world.closedStreams == [name])
        // The client returns later: the stream opens as a new instance.
        world.serverMode = .up
        world.trigger(.userRetry)
        world.settle()
        let view = world.clients[0].views[handle]
        #expect(view?.info?.resumed == false)
        #expect(view?.info?.stream == "s-epoch-1-2")
        #expect(view?.resets == 2)
    }

    @Test("after a daemon restart the stream opens as a new instance of the new epoch")
    func daemonRestart() {
        let world = liveWorld()
        let handle = world.openStream(term())
        world.settle()
        world.emit(to: handle, count: 5_000)
        world.settle()
        world.restartServer()
        world.run(until: { world.clients[0].state == .live })
        world.settle()
        let view = world.clients[0].views[handle]
        #expect(view?.info?.stream == "s-epoch-2-1")
        #expect(view?.info?.resumed == false)
        #expect(view?.position == 0)
        #expect(view?.resets == 2)
    }

    @Test("a client holds 4 streams at most")
    func streamLimit() throws {
        let world = liveWorld()
        let handles = (0..<5).map { _ in world.openStream(term()) }
        world.settle()
        #expect(world.clients[0].views[handles[4]]?.events == [.closed(.limit)])
        #expect(world.hub.streamCount == 4)
        #expect(handles.prefix(4).allSatisfy { world.clients[0].views[$0]?.snapshots == 1 })

        // The daemon has the same limit for a client that does not obey.
        var peer = try RawPeer.open()
        for sid in 1...5 { peer.openStream(sid: UInt32(sid)) }
        let closed = try peer.messages().compactMap { message -> StreamClosed? in
            if case .streamClosed(let closed) = message { return closed }
            return nil
        }
        #expect(closed == [StreamClosed(sid: 5, code: .limit)])
    }

    @Test("the daemon refuses a stream.open that breaks a rule")
    func openRules() throws {
        var peer = try RawPeer.open()
        peer.openStream(sid: 5)
        _ = try peer.messages()
        // A sid must be above each earlier sid.
        peer.openStream(sid: 5)
        peer.openStream(sid: 3)
        // The window must be from 32,768 to 65,536.
        peer.openStream(sid: 6, window: 32_767)
        peer.openStream(sid: 7, window: 65_537)
        peer.openStream(sid: 8, kind: .unrecognized("x.future"))
        peer.openStream(sid: 9, window: 32_768)
        let answers = try peer.messages()
        #expect(answers.count == 6)
        for message in answers.prefix(2) {
            guard case .error(let error) = message else {
                Issue.record("not an error: \(message)")
                continue
            }
            #expect(error.code == .badMessage)
        }
        #expect(answers[2] == .streamClosed(StreamClosed(sid: 6, code: .limit)))
        #expect(answers[3] == .streamClosed(StreamClosed(sid: 7, code: .limit)))
        #expect(answers[4] == .streamClosed(StreamClosed(sid: 8, code: .error)))
        #expect(answers[5].type == "stream.opened")
        #expect(peer.hub.streamCount == 2)
    }

    @Test("the daemon answers a message for an unknown stream with error unknown_stream, and a grant above the window with error limit")
    func streamErrors() throws {
        var peer = try RawPeer.open()
        peer.send(.streamCredit(StreamCredit(sid: 4, bytes: 100)))
        peer.send(.streamResize(StreamDimensions(sid: 4, cols: 80, rows: 24)))
        peer.send(.streamClose(sid: 4))
        peer.send(StreamFrame(header: StreamFrameHeader(type: .input, sid: 4, offset: 0), bytes: [1]).encoded())
        peer.openStream(sid: 5)
        peer.send(.streamCredit(StreamCredit(sid: 5, bytes: 1)))
        peer.send(.streamCredit(StreamCredit(sid: 5, bytes: 0)))
        let codes = try peer.messages().compactMap { message -> ErrorCode? in
            if case .error(let error) = message { return error.code }
            return nil
        }
        #expect(codes == [.unknownStream, .unknownStream, .unknownStream, .unknownStream, .limit, .limit])
        #expect(!peer.closed)
    }

    @Test("input with a wrong offset closes the stream with error")
    func inputOffset() throws {
        var peer = try RawPeer.open()
        peer.openStream(sid: 1)
        _ = try peer.messages()
        peer.send(StreamFrame(header: StreamFrameHeader(type: .input, sid: 1, offset: 0), bytes: [1, 2, 3]).encoded())
        peer.send(StreamFrame(header: StreamFrameHeader(type: .input, sid: 1, offset: 3), bytes: [4]).encoded())
        #expect(peer.effects.contains(.streamInput(stream: "s-epoch-1-1", bytes: [1, 2, 3])))
        #expect(peer.effects.contains(.streamInput(stream: "s-epoch-1-1", bytes: [4])))
        peer.send(StreamFrame(header: StreamFrameHeader(type: .input, sid: 1, offset: 9), bytes: [5]).encoded())
        #expect(try { try peer.messages() }() == [.streamClosed(StreamClosed(sid: 1, code: .error))])
        #expect(peer.effects.contains(.closeStream(stream: "s-epoch-1-1")))
        #expect(peer.hub.streamCount == 0)
        #expect(!peer.closed)
    }

    @Test("bulk frames of two streams go out in turn, and a control frame passes them")
    func roundRobinAndControlFirst() throws {
        var peer = try RawPeer.open()
        peer.openStream(sid: 1)
        peer.openStream(sid: 2)
        _ = try peer.messages()
        // Both streams have more output than one window.
        peer.handle(peer.hub.streamOutput(stream: "s-epoch-1-1", bytes: [UInt8](repeating: 1, count: 200_000)))
        peer.handle(peer.hub.streamOutput(stream: "s-epoch-1-2", bytes: [UInt8](repeating: 2, count: 200_000)))
        // One bulk frame is on its way when the ping arrives.
        let first = peer.hub.nextOutbound(peer.id).bytes ?? []
        #expect(first.count == 5 + 16 + 16_384)
        peer.handle(peer.hub.receive(ControlMessage.ping(n: 1).encodedFrame(), from: peer.id, now: .zero))
        // The pong is the next frame: it waits for one bulk frame at most.
        let second = peer.hub.nextOutbound(peer.id).bytes ?? []
        #expect(second == ControlMessage.pong(n: 1, head: 0).encodedFrame())
        peer.drain()
        let frames = try peer.frames().compactMap { $0.kind == .stream ? StreamFrame(payload: $0.payload) : nil }
        // One window of each stream: 4 frames of 16,384 bytes. The first frame of stream 1 left before.
        #expect(frames.map(\.header.sid) == [2, 1, 2, 1, 2, 1, 2])
        #expect(frames.allSatisfy { $0.bytes.count == 16_384 })
        #expect(frames.filter { $0.header.sid == 2 }.map(\.header.offset) == [0, 16_384, 32_768, 49_152])
    }

    @Test("the round trip of a ping has a bound while 4 streams flood a slow link")
    func controlDelayUnderFlood() {
        // A ping each 200 ms gives 20 round trips in 4 s of virtual time.
        var timing = Timing.standard
        timing.pingInterval = 200
        let world = SimWorld(timing: timing)
        // The link carries 16,384 bytes in each 10 ms, in the direction of the client: 1,638,400 bytes in each second.
        // The 4 streams write 4,800,000 bytes in each second.
        world.plans = { _ in (.none, FaultPlan(slowReader: .init(bytes: 16_384, everyMs: 10))) }
        world.start()
        world.settle()
        let handles = (0..<4).map { _ in world.openStream(term()) }
        world.run(for: 1_000)
        var worst: Int64 = 0
        var total = 0
        var pongs: Set<Instant> = []
        for _ in 0..<80 {
            for handle in handles { world.emit(to: handle, count: 60_000) }
            total += 60_000
            world.run(for: 50)
            let status = world.clients[0].session.status
            worst = max(worst, status.roundTripMs ?? 0)
            if let at = status.lastPongAt { pongs.insert(at) }
        }
        print("virtual flood: 4 streams, \(total) bytes each, \(pongs.count) pongs, worst ping round trip \(worst) ms")
        #expect(pongs.count >= 15)
        // In front of the pong: one bulk frame that the daemon must write first, then one socket buffer of 65,536 bytes.
        // The link needs 7 reads of 10 ms for them. With no priority, the 4 windows of 262,144 bytes need 160 ms.
        #expect(worst <= 70)
        #expect(world.clients[0].state == .live)
        #expect(world.clients[0].connects == 1)
        #expect(handles.allSatisfy { world.clients[0].views[$0]?.contentFaults == 0 })
        #expect(handles.allSatisfy { (world.clients[0].views[$0]?.bytesSeen ?? 0) > 1_000_000 })
        #expect(world.clients[0].session.status.lastPongAt != nil)
    }

    @Test("a stream of a client that returns as a new process starts again; the old instance gives its place")
    func lingeringGivesPlace() throws {
        var first = try RawPeer.open()
        for sid in 1...4 { first.openStream(sid: UInt32(sid)) }
        #expect({ first.hub.connectionClosed(first.id, now: .zero) }().isEmpty)
        #expect(first.hub.streamCount == 4)
        // The same client instance returns and opens a stream with no resume.
        var second = try RawPeer(hub: first.hub)
        second.send(OrchProtocol.preface + RawPeer.hello())
        second.openStream(sid: 1)
        #expect(second.effects.contains(.closeStream(stream: "s-epoch-1-1")))
        #expect(second.hub.streamCount == 4)
        // Another client instance cannot take a stream that it does not own.
        var other = try RawPeer(hub: second.hub)
        other.send(OrchProtocol.preface + RawPeer.hello(instance: "app-other"))
        _ = try other.messages()
        let resume = StreamResume(stream: "s-epoch-1-2", offset: 0)
        let open = StreamOpen(
            sid: 1, kind: .term, target: agentKey("auth-fixes"), cols: 80, rows: 24, window: 65_536, mode: .readWrite,
            resume: resume)
        other.send(.streamOpen(open))
        // The daemon opens a new instance at the provider. It does not attach the other client to the old one.
        let requests = other.effects.compactMap { effect -> ServerHub.StreamOpenRequest? in
            if case .openStream(let request) = effect { return request }
            return nil
        }
        #expect(requests.map(\.stream) == ["s-epoch-1-6"])
        #expect(requests.first?.client.instance == "app-other")
        #expect(try { try other.messages() }().isEmpty)
    }

    @Test("a stream fault of the daemon makes the client open the stream again, 3 times at most")
    func clientStreamFaults() throws {
        let config = ClientSession.Configuration(client: ClientInfo(name: "test-app", version: "0.1.0", instance: "app-0"), seed: 1)
        var session = ClientSession(configuration: config, now: .zero)
        _ = session.start(now: .zero)
        _ = session.connected(link: 1, now: .zero)
        let begin = SyncBegin(mode: .snapshot, epoch: "epoch-1", head: 0)
        _ = session.receive(
            OrchProtocol.preface + ControlMessage.welcome(sampleWelcome()).encodedFrame()
                + ControlMessage.syncBegin(begin).encodedFrame()
                + ControlMessage.syncEnd(SyncEnd(head: 0, eventsLost: true)).encodedFrame(), link: 1, now: .zero)
        #expect(session.status.state == .live)
        let handle = session.openStream(term(), now: .zero).handle
        var decoder = FrameDecoder(expectPreface: true, maxControlPayload: 1 << 20, maxStreamPayload: 1 << 20)
        func sent() throws -> [ControlMessage] {
            while let bytes = session.nextOutbound(link: 1, now: .zero) { decoder.append(bytes) }
            var messages: [ControlMessage] = []
            while let frame = try decoder.next() { messages.append(try ControlMessage.decode(payload: frame.payload)) }
            return messages
        }
        _ = try sent()
        var closed = false
        for sid in UInt32(1)...4 {
            let opened = StreamOpened(sid: sid, stream: "s-1", resumed: false, offset: 0, cols: 120, rows: 40, snapshot: .none)
            // The daemon sends data at a wrong offset.
            let bad = StreamFrame(header: StreamFrameHeader(type: .data, sid: sid, offset: 77), bytes: [1])
            let effects = session.receive(ControlMessage.streamOpened(opened).encodedFrame() + bad.encoded(), link: 1, now: .zero)
            let messages = try sent()
            if sid < 4 {
                #expect(effects.contains(.stream(handle, .interrupted(inputMayBeLost: false))))
                #expect(messages.map(\.type) == ["stream.close", "stream.open"])
                if case .streamOpen(let open) = messages.last {
                    #expect(open.sid == sid + 1)
                    #expect(open.resume == nil)
                }
            } else {
                closed = effects.contains(.stream(handle, .closed(.error)))
                #expect(messages.map(\.type) == ["stream.close"])
            }
        }
        #expect(closed)
        #expect(session.streamCount == 0)
        #expect(session.status.state == .live)
    }

    /// Random output, random views and random link faults for one seed.
    private func faultScenario(seed: Int) -> (world: SimWorld, handles: [StreamHandle]) {
        var limits = Limits.standard
        limits.streamRing = 60_000
        let world = SimWorld(seed: UInt64(seed) &* 15_485_863 &+ 5, limits: limits)
        var random = SeededRandom(seed: UInt64(seed))
        // Each third seed has a link with no fault: there the drop rule runs, and no reconnect hides it.
        if seed % 3 != 0 {
            world.plans = { random in
                (
                    FaultPlan.random(seed: random.next(), maxOffset: 100_000),
                    FaultPlan.random(seed: random.next(), maxOffset: 100_000)
                )
            }
        }
        world.start()
        let handles = [world.openStream(term()), world.openStream(term(.readOnly, window: 32_768))]
        for _ in 0..<80 {
            switch random.next(in: 0...9) {
            case 0, 1, 2, 3, 4: world.emit(to: handles[random.next(in: 0...1)], count: random.next(in: 1...20_000))
            case 5: world.clients[0].autoConsume.toggle()
            case 6: world.consume(handles[random.next(in: 0...1)], random.next(in: 1...50_000))
            case 7: world.cutLink()
            // A burst above the ring: the daemon drops the bytes that wait and sends a new snapshot.
            case 8: world.emit(to: handles[random.next(in: 0...1)], count: 150_000)
            default: break
            }
            world.run(for: Int64(random.next(in: 0...1_500)))
        }
        // The faults stop, and the view takes each byte.
        // A link that stalled before stays half-open until the dead time, so the wait is longer than that time.
        world.plans = { _ in (.none, .none) }
        world.clients[0].autoConsume = true
        world.cutLink()
        var arrived = false
        for _ in 0..<240 where !arrived {
            world.consumeAll()
            world.run(for: 500)
            arrived = world.clients[0].state == .live && handles.allSatisfy { handle in
                guard let view = world.clients[0].views[handle], let name = view.info?.stream else { return false }
                return view.position != nil && view.position == world.terminals[name]?.total
            }
        }
        return (world, handles)
    }

    @Test("with random link faults each view gets correct bytes and arrives at the newest byte")
    func streamProperty() async {
        await forEachSeed(propertySeeds(200)) { seed in self.streamProperty(seed: seed) }
    }

    /// One seed of `streamProperty`.
    private func streamProperty(seed: Int) {
        let (world, handles) = faultScenario(seed: seed)
        #expect(!world.clients[0].logs.contains { $0.contains("stream fault") }, "seed \(seed): \(world.clients[0].logs)")
        #expect(!world.hubLogs.contains { $0.contains("protocol error") }, "seed \(seed): \(world.hubLogs)")
        for handle in handles {
            let view = world.clients[0].views[handle]
            #expect(view?.contentFaults == 0, "seed \(seed)")
            #expect(view?.closed == nil, "seed \(seed)")
            guard let name = view?.info?.stream, let terminal = world.terminals[name] else {
                Issue.record("seed \(seed): the view has no open stream")
                continue
            }
            #expect(view?.position == terminal.total, "seed \(seed): the view is at \(String(describing: view?.position)) of \(terminal.total)")
        }
        // Each stream instance that the provider opened is still open, or the daemon closed it. None is lost.
        #expect(world.terminals.count == world.hub.streamCount, "seed \(seed)")
    }

    @Test("the fault scenario of the stream property test meets resume, restart and the drop rule")
    func streamPropertyCoverage() {
        var resumed = 0
        var restarted = 0
        var resets = 0
        var interrupted = 0
        var bytes = 0
        for seed in 0..<30 {
            let (world, handles) = faultScenario(seed: seed)
            for handle in handles {
                guard let view = world.clients[0].views[handle] else { continue }
                bytes += view.bytesSeen
                resets += view.resets
                for event in view.events {
                    switch event {
                    case .opened(let info): if info.resumed { resumed += 1 } else { restarted += 1 }
                    case .interrupted: interrupted += 1
                    default: break
                    }
                }
            }
        }
        print("stream property coverage, 30 seeds: resumed \(resumed), opened new \(restarted), resets \(resets), interrupted \(interrupted), bytes \(bytes)")
        #expect(resumed > 20)
        #expect(restarted > 60)
        #expect(interrupted > 100)
        // More snapshots than opens: the drop rule ran.
        #expect(resets > restarted + 5)
        #expect(bytes > 3_000_000)
    }
}

extension RawPeer {
    /// Sends `stream.open` and answers the request of the hub as a provider with no snapshot.
    mutating func openStream(
        sid: UInt32, kind: StreamKind = .term, mode: StreamMode = .readWrite, window: Int = 65_536
    ) {
        let before = effects.count
        send(.streamOpen(StreamOpen(sid: sid, kind: kind, target: agentKey("auth-fixes"), cols: 80, rows: 24, window: window, mode: mode, resume: nil)))
        for effect in effects[before...] {
            if case .openStream(let request) = effect {
                handle(hub.streamOpenResult(stream: request.stream, result: .opened(cols: 80, rows: 24, snapshot: .none), now: .zero))
            }
        }
        drain()
    }
}

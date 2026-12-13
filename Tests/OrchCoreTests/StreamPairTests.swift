import OrchCore
import Testing

/// A sender and a receiver with no link between them: each frame of the sender goes to the receiver at once.
private struct StreamPair {
    var sender: StreamSender
    var receiver: StreamReceiver
    var written: UInt64 = 0
    /// The bytes that the view got, without snapshot bytes.
    var data: [UInt8] = []
    var snapshot: [UInt8] = []
    var resets = 0
    var snapshots = 0
    var inSnapshot = false
    /// The offset of the next byte of `data`, from the last snapshot.
    var position: UInt64 = 0
    var contentFaults = 0
    var largestFrame = 0
    var frames = 0

    init(window: Int = 65_536, kind: SnapshotKind = .none, limits: Limits = .standard) {
        sender = StreamSender(window: window, snapshotKind: kind, limits: limits)
        receiver = StreamReceiver(window: window, offset: 0, expectsSnapshot: kind != .none)
    }

    mutating func write(_ count: Int) {
        sender.append(terminalBytes(from: written, count: count))
        written += UInt64(count)
    }

    /// Moves frames until the sender has no frame. Returns the payload byte count.
    /// The receiver throws when the sender passes the credit or breaks an offset rule.
    @discardableResult
    mutating func pump(maxFrames: Int = .max) throws -> Int {
        var moved = 0
        var count = 0
        while count < maxFrames {
            let before = sender.availableCredit
            guard let frame = sender.nextFrame(sid: 1) else { break }
            count += 1
            frames += 1
            #expect(frame.bytes.count <= before, "a frame larger than the credit")
            #expect(frame.bytes.count <= sender.maxChunk)
            largestFrame = max(largestFrame, frame.bytes.count)
            moved += frame.bytes.count
            for output in try receiver.receive(frame) {
                switch output {
                case .reset:
                    resets += 1
                    inSnapshot = true
                    snapshot = []
                case .bytes(let bytes):
                    if inSnapshot {
                        snapshot.append(contentsOf: bytes)
                    } else {
                        for byte in bytes {
                            if byte != terminalByte(at: position) { contentFaults += 1 }
                            position += 1
                        }
                        data.append(contentsOf: bytes)
                    }
                case .snapshotComplete:
                    inSnapshot = false
                    snapshots += 1
                    position = receiver.expectedOffset
                }
            }
        }
        return moved
    }

    /// The view takes bytes. A grant goes to the sender at once.
    mutating func consume(_ bytes: Int) {
        if let grant = receiver.consumed(bytes) {
            #expect({ sender.grant(grant) }(), "a grant above the window")
        }
    }
}

@Suite("Stream sender and receiver")
struct StreamPairTests {
    @Test("the sender stops at the window, and continues after a grant")
    func window() throws {
        var pair = StreamPair()
        pair.write(200_000)
        #expect(try { try pair.pump() }() == 65_536)
        #expect(pair.sender.availableCredit == 0)
        #expect(!pair.sender.canSend)
        #expect(pair.largestFrame == 16_384)
        // The view took less than half a window: no grant.
        pair.consume(32_767)
        #expect(try { try pair.pump() }() == 0)
        pair.consume(1)
        #expect(try { try pair.pump() }() == 32_768)
        pair.consume(65_536)
        #expect(try { try pair.pump() }() == 65_536)
        #expect(pair.contentFaults == 0)
        #expect(pair.data == terminalBytes(from: 0, count: 163_840))
    }

    @Test("the sender never passes the credit, with random writes and a random view")
    func neverPassesCredit() async {
        await forEachSeed(propertySeeds(200)) { seed in try self.neverPassesCredit(seed: seed) }
    }

    /// One seed of `neverPassesCredit`.
    private func neverPassesCredit(seed: Int) throws {
        var random = SeededRandom(seed: UInt64(seed))
        let kinds: [SnapshotKind] = [.none, .tail, .screen]
        let kind = kinds[random.next(in: 0...2)]
        let window = [32_768, 40_000, 65_536][random.next(in: 0...2)]
        var limits = Limits.standard
        limits.streamRing = 100_000
        var pair = StreamPair(window: window, kind: kind, limits: limits)
        var unconsumed = 0
        for _ in 0..<300 {
            switch random.next(in: 0...5) {
            case 0, 1: pair.write(random.next(in: 1...30_000))
            case 2:
                let taken = min(unconsumed, random.next(in: 1...70_000))
                pair.consume(taken)
                unconsumed -= taken
            case 3:
                if pair.sender.takeSnapshotRequest() { pair.sender.setSnapshot(Array("screen".utf8)) }
            default: unconsumed += try pair.pump(maxFrames: random.next(in: 1...6))
            }
            // The credit of the sender is never above what the view has room for.
            #expect(pair.sender.availableCredit + unconsumed <= window, "seed \(seed)")
        }
        // At the end the view takes all, and the stream arrives at the newest byte.
        for _ in 0..<64 {
            if pair.sender.takeSnapshotRequest() { pair.sender.setSnapshot(Array("screen".utf8)) }
            unconsumed += try pair.pump()
            pair.consume(unconsumed)
            unconsumed = 0
        }
        #expect(pair.sender.isDrained, "seed \(seed)")
        #expect(pair.receiver.expectedOffset == pair.written, "seed \(seed)")
        #expect(pair.contentFaults == 0, "seed \(seed)")
    }

    @Test("kind none: after a drop, an empty snapshot with RESET marks the jump, then data continues at the new offset")
    func dropRuleNone() throws {
        var pair = StreamPair(kind: .none)
        pair.write(65_536)
        try pair.pump()
        #expect(pair.resets == 0)
        // The view takes nothing. 1,048,576 bytes can wait; one more byte drops them.
        pair.write(1_048_576)
        #expect(try { try pair.pump() }() == 0)
        pair.write(1)
        #expect(!pair.sender.canSend)
        // Less than one chunk of credit: the snapshot waits.
        pair.consume(32_768)
        #expect(pair.sender.availableCredit == 32_768)
        let moved = try pair.pump()
        #expect(pair.resets == 1)
        #expect(pair.snapshots == 1)
        #expect(pair.snapshot.isEmpty)
        #expect(moved == 0)
        #expect(pair.receiver.expectedOffset == pair.written)
        pair.write(1_000)
        #expect(try { try pair.pump() }() == 1_000)
        #expect(pair.contentFaults == 0)
    }

    @Test("the new snapshot after a drop waits for a credit of one chunk")
    func dropWaitsForCredit() throws {
        var limits = Limits.standard
        limits.streamRing = 100_000
        var pair = StreamPair(window: 65_536, kind: .tail, limits: limits)
        try pair.pump()
        #expect(pair.snapshots == 1)
        pair.write(65_536)
        try pair.pump()
        pair.write(100_001)
        #expect(pair.sender.availableCredit == 0)
        #expect(try { try pair.pump() }() == 0)
        #expect(pair.resets == 1)
        pair.consume(65_536)
        // The credit is 65,536 now: the tail snapshot starts, with the newest 65,536 bytes at most.
        #expect(try { try pair.pump() }() == 65_536)
        #expect(pair.resets == 2)
        #expect(pair.snapshots == 2)
        #expect(pair.snapshot == terminalBytes(from: pair.written - 65_536, count: 65_536))
        #expect(pair.receiver.expectedOffset == pair.written)
    }

    @Test("kind screen: the sender asks for a snapshot one time, and data waits for it")
    func screenSnapshot() throws {
        var pair = StreamPair(kind: .screen)
        #expect({ pair.sender.takeSnapshotRequest() }())
        #expect(!{ pair.sender.takeSnapshotRequest() }())
        pair.write(500)
        #expect(try { try pair.pump() }() == 0)
        #expect(pair.receiver.resumeOffset == nil)
        pair.sender.setSnapshot(Array("picture".utf8))
        pair.write(300)
        #expect(try { try pair.pump() }() == 7 + 300)
        #expect(pair.resets == 1)
        #expect(pair.snapshot == Array("picture".utf8))
        // Data continues after the bytes that the snapshot shows.
        #expect(pair.data == terminalBytes(from: 500, count: 300))
        #expect(pair.receiver.resumeOffset == 800)

        // A drop while the credit is 0: the sender asks again when the credit allows a chunk.
        pair.write(65_229)
        try pair.pump()
        #expect(pair.sender.availableCredit == 0)
        pair.write(1_048_577)
        #expect(!{ pair.sender.takeSnapshotRequest() }())
        pair.consume(65_536)
        #expect({ pair.sender.takeSnapshotRequest() }())
        #expect(try { try pair.pump() }() == 0)
        pair.sender.setSnapshot(Array("second".utf8))
        try pair.pump()
        #expect(pair.resets == 2)
        #expect(pair.snapshot == Array("second".utf8))
        #expect(pair.receiver.expectedOffset == pair.written)
        #expect(pair.contentFaults == 0)
    }

    @Test("a snapshot larger than one window arrives in parts while the view takes bytes")
    func largeSnapshot() throws {
        var pair = StreamPair(window: 32_768, kind: .screen)
        _ = pair.sender.takeSnapshotRequest()
        let picture = (0..<100_000).map { UInt8(truncatingIfNeeded: $0) }
        pair.sender.setSnapshot(picture)
        var rounds = 0
        while pair.snapshots == 0, rounds < 100 {
            pair.consume(try pair.pump())
            rounds += 1
        }
        #expect(pair.snapshot == picture)
        #expect(pair.resets == 1)
        #expect(rounds > 2)
    }

    @Test("resume continues at the offset of the client when the ring holds the byte")
    func resume() throws {
        var limits = Limits.standard
        limits.streamRing = 100_000
        var pair = StreamPair(kind: .none, limits: limits)
        pair.write(50_000)
        try pair.pump()
        // The link drops. The daemon reads the terminal as before.
        pair.write(60_000)
        let offset = try #require(pair.receiver.resumeOffset)
        #expect(offset == 50_000)
        #expect({ pair.sender.resume(at: offset, window: 65_536) }())
        pair.receiver = StreamReceiver(window: 65_536, offset: pair.sender.sendOffset)
        #expect(try { try pair.pump() }() == 60_000)
        #expect(pair.data == terminalBytes(from: 0, count: 110_000))

        // The ring lost the byte at the offset: no resume. The stream starts again with a snapshot mark.
        pair.write(200_000)
        #expect(!{ pair.sender.resume(at: 110_000, window: 65_536) }())
        pair.sender.restart(window: 65_536)
        #expect(pair.sender.sendOffset == pair.written)
        pair.receiver = StreamReceiver(window: 65_536, offset: pair.sender.sendOffset)
        try pair.pump()
        #expect(pair.resets == 1)
        #expect(pair.receiver.expectedOffset == pair.written)
        // An offset after the end is not in the ring.
        #expect(!{ pair.sender.resume(at: pair.written + 1, window: 65_536) }())
        #expect({ pair.sender.resume(at: pair.written, window: 65_536) }())
    }

    @Test("the receiver refuses each frame that breaks a rule")
    func receiverFaults() throws {
        func data(_ offset: UInt64, _ count: Int) -> StreamFrame {
            StreamFrame(header: StreamFrameHeader(type: .data, sid: 1, offset: offset), bytes: [UInt8](repeating: 1, count: count))
        }
        func snapshot(_ flags: StreamFrameFlags, _ offset: UInt64, _ count: Int = 1) -> StreamFrame {
            StreamFrame(
                header: StreamFrameHeader(type: .snapshot, flags: flags, sid: 1, offset: offset),
                bytes: [UInt8](repeating: 2, count: count))
        }
        var receiver = StreamReceiver(window: 100, offset: 10)
        #expect(try { try receiver.receive(data(10, 5)) }() == [.bytes([1, 1, 1, 1, 1])])
        #expect(throws: StreamFault.offset(expected: 15, got: 16)) { try receiver.receive(data(16, 1)) }
        #expect(throws: StreamFault.offset(expected: 15, got: 10)) { try receiver.receive(data(10, 1)) }

        var credit = StreamReceiver(window: 100, offset: 0)
        #expect(throws: StreamFault.credit) { try credit.receive(data(0, 101)) }

        var noStart = StreamReceiver(window: 100, offset: 0)
        #expect(throws: StreamFault.self) { try noStart.receive(snapshot([], 0)) }

        var inside = StreamReceiver(window: 100, offset: 0, expectsSnapshot: true)
        #expect(inside.resumeOffset == nil)
        #expect(try { try inside.receive(snapshot([.reset], 40)) }() == [.reset, .bytes([2])])
        #expect(inside.resumeOffset == nil)
        #expect(throws: StreamFault.self) { try inside.receive(data(40, 1)) }

        var whole = StreamReceiver(window: 100, offset: 0, expectsSnapshot: true)
        #expect(try { try whole.receive(snapshot([.reset, .last], 40)) }() == [.reset, .bytes([2]), .snapshotComplete])
        #expect(whole.expectedOffset == 40)
        #expect(whole.resumeOffset == 40)
        #expect(try { try whole.receive(data(40, 2)) }() == [.bytes([1, 1])])

        var input = StreamReceiver(window: 100, offset: 0)
        let frame = StreamFrame(header: StreamFrameHeader(type: .input, sid: 1, offset: 0), bytes: [1])
        #expect(throws: StreamFault.self) { try input.receive(frame) }
    }

    @Test("a view that reports more bytes than it got cannot grant above the window")
    func overReport() {
        var window = ReceiveWindow(window: 100)
        #expect({ window.received(60) }())
        #expect({ window.consumed(1_000) }() == 60)
        #expect(window.senderCredit == 100)
        #expect({ window.consumed(1_000) }() == nil)
    }

    @Test("bytes that the view held before a new attach give no grant")
    func carriedBytes() throws {
        var receiver = StreamReceiver(window: 100, offset: 0, carried: 80)
        let frame = StreamFrame(header: StreamFrameHeader(type: .data, sid: 1, offset: 0), bytes: [UInt8](repeating: 1, count: 50))
        _ = try receiver.receive(frame)
        #expect({ receiver.consumed(80) }() == nil)
        #expect({ receiver.consumed(49) }() == nil)
        #expect({ receiver.consumed(1) }() == 50)
    }
}

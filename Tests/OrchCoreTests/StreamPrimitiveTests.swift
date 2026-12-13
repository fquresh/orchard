import OrchCore
import Testing

@Suite("Stream primitives")
struct StreamPrimitiveTests {
    @Test("the byte ring keeps the newest bytes and their offsets")
    func byteRing() {
        var ring = ByteRing(capacity: 8, startOffset: 100)
        #expect(ring.startOffset == 100)
        #expect(ring.read(from: 100, maxCount: 4) == [])
        ring.append([1, 2, 3, 4, 5])
        #expect(ring.endOffset == 105)
        #expect(ring.read(from: 100, maxCount: 3) == [1, 2, 3])
        #expect(ring.read(from: 103, maxCount: 10) == [4, 5])
        ring.append([6, 7, 8, 9, 10])
        #expect(ring.startOffset == 102)
        #expect(ring.endOffset == 110)
        #expect(ring.read(from: 101, maxCount: 1) == nil)
        #expect(ring.read(from: 102, maxCount: 100) == [3, 4, 5, 6, 7, 8, 9, 10])
        #expect(ring.read(from: 110, maxCount: 5) == [])
        #expect(ring.read(from: 111, maxCount: 5) == nil)
        #expect(ring.tail(maxCount: 3) == [8, 9, 10])
        #expect(ring.tail(maxCount: 100).count == 8)
        #expect(ring.contains(offset: 110))
        #expect(!ring.contains(offset: 101))
        // One append that is larger than the ring keeps its newest part.
        ring.append((0..<20).map { UInt8($0) })
        #expect(ring.endOffset == 130)
        #expect(ring.read(from: 122, maxCount: 8) == [12, 13, 14, 15, 16, 17, 18, 19])
    }

    @Test("the byte ring equals a simple model for random input")
    func byteRingModel() async {
        await forEachSeed(propertySeeds(100)) { seed in self.byteRingModel(seed: seed) }
    }

    /// One seed of `byteRingModel`.
    private func byteRingModel(seed: Int) {
        var random = SeededRandom(seed: UInt64(seed))
        let capacity = random.next(in: 1...40)
        var ring = ByteRing(capacity: capacity)
        var model: [UInt8] = []
        for _ in 0..<random.next(in: 1...40) {
            let chunk = (0..<random.next(in: 0...60)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            ring.append(chunk)
            model.append(contentsOf: chunk)
            let start = max(0, model.count - capacity)
            #expect(ring.endOffset == UInt64(model.count), "seed \(seed)")
            #expect(ring.startOffset == UInt64(start), "seed \(seed)")
            let offset = random.next(in: 0...model.count)
            let count = random.next(in: 0...50)
            let expected: [UInt8]? = offset < start ? nil : Array(model[offset..<min(model.count, offset + count)])
            #expect(ring.read(from: UInt64(offset), maxCount: count) == expected, "seed \(seed)")
        }
    }

    @Test("the send credit never goes below zero or above the window")
    func sendCredit() {
        var credit = SendCredit(window: 100)
        #expect({ credit.consume(60) }())
        #expect(!{ credit.consume(41) }())
        #expect(credit.available == 40)
        #expect({ credit.consume(40) }())
        #expect(!{ credit.consume(1) }())
        #expect({ credit.consume(0) }())
        #expect({ credit.grant(50) }())
        #expect(credit.available == 50)
        // A grant above the window is a fault of the peer. The credit stops at the window.
        #expect(!{ credit.grant(51) }())
        #expect(credit.available == 100)
        #expect(!{ credit.grant(-1) }())
        #expect(!{ credit.consume(-1) }())
    }

    @Test("the receive window grants after half a window went to the view")
    func receiveWindow() {
        var window = ReceiveWindow(window: 100)
        #expect({ window.received(100) }())
        #expect(!{ window.received(1) }())
        #expect({ window.consumed(49) }() == nil)
        #expect({ window.consumed(1) }() == 50)
        #expect(window.senderCredit == 50)
        #expect({ window.consumed(0) }() == nil)
        #expect({ window.received(50) }())
        // The view holds 100 bytes. A larger count stops at 100.
        #expect({ window.consumed(120) }() == 100)
        #expect(window.senderCredit == 100)
        #expect({ window.consumed(0) }() == nil)
    }

    @Test("a sender and a receiver with credits: the sender never passes the credit")
    func creditProperty() async {
        await forEachSeed(propertySeeds(100)) { seed in self.creditProperty(seed: seed) }
    }

    /// One seed of `creditProperty`.
    private func creditProperty(seed: Int) {
        var random = SeededRandom(seed: UInt64(seed))
        let size = random.next(in: 16...512)
        var credit = SendCredit(window: size)
        var window = ReceiveWindow(window: size)
        var inFlight = 0
        var atView = 0
        var sent = 0
        var grants: [Int] = []
        for _ in 0..<500 {
            switch random.next(in: 0...3) {
            case 0, 1:
                let want = random.next(in: 1...64)
                let frame = min(want, credit.available)
                if frame > 0 {
                    #expect({ credit.consume(frame) }())
                    #expect({ window.received(frame) }(), "seed \(seed): the receiver saw more bytes than its credit")
                    inFlight += frame
                    sent += frame
                }
            case 2:
                let take = min(inFlight, random.next(in: 0...96))
                inFlight -= take
                atView += take
                if let grant = window.consumed(take) { grants.append(grant) }
            default:
                if !grants.isEmpty {
                    let accepted = credit.grant(grants.removeFirst())
                    #expect(accepted, "seed \(seed)")
                }
            }
            #expect(inFlight <= size, "seed \(seed): more bytes wait than one window")
            #expect(credit.available >= 0)
        }
        #expect(sent == inFlight + atView)
    }

    @Test("control frames go first, in their order")
    func controlFirst() {
        var scheduler = SendScheduler()
        scheduler.markReady(1)
        scheduler.enqueueControl([0xA1])
        scheduler.enqueueControl([0xA2, 0xA2], counted: false)
        scheduler.enqueueControl([0xA3])
        #expect(scheduler.countedControlBytes == 2)
        #expect(scheduler.pendingControlFrames == 3)
        var out: [[UInt8]] = []
        var bulkLeft = 2
        while let frame = scheduler.next(bulk: { _ in
            guard bulkLeft > 0 else { return nil }
            bulkLeft -= 1
            return [0xB0]
        }) { out.append(frame) }
        #expect(out == [[0xA1], [0xA2, 0xA2], [0xA3], [0xB0], [0xB0]])
        #expect(scheduler.countedControlBytes == 0)
        #expect(!scheduler.hasWork)
    }

    @Test("bulk frames go in round robin over the streams")
    func roundRobin() {
        var scheduler = SendScheduler()
        var waiting: [UInt32: Int] = [1: 4, 2: 2, 3: 3]
        for sid in [UInt32(1), 2, 3] { scheduler.markReady(sid) }
        var order: [UInt32] = []
        while let frame = scheduler.next(bulk: { sid in
            guard let left = waiting[sid], left > 0 else { return nil }
            waiting[sid] = left - 1
            return [UInt8(sid)]
        }) { order.append(UInt32(frame[0])) }
        #expect(order == [1, 2, 3, 1, 2, 3, 1, 3, 1])
        // A stream that got data again goes to the end of the order.
        waiting = [1: 1, 2: 1]
        scheduler.markReady(2)
        scheduler.markReady(1)
        scheduler.markReady(2)
        order = []
        while let frame = scheduler.next(bulk: { sid in
            guard let left = waiting[sid], left > 0 else { return nil }
            waiting[sid] = left - 1
            return [UInt8(sid)]
        }) { order.append(UInt32(frame[0])) }
        #expect(order == [2, 1])
    }

    @Test("a control frame passes a flood after one bulk frame at most")
    func controlPassesFlood() {
        var scheduler = SendScheduler()
        for sid in [UInt32(1), 2, 3, 4] { scheduler.markReady(sid) }
        let flood: (UInt32) -> [UInt8]? = { sid in [UInt8(sid)] }
        for round in 0..<1_000 {
            _ = scheduler.next(bulk: flood)
            if round % 37 == 0 {
                scheduler.enqueueControl([0xFF])
                // The very next pull gives the control frame: its delay is the one bulk frame that the socket has now.
                #expect({ scheduler.next(bulk: flood) }() == [0xFF])
            }
        }
    }

    @Test("a removed stream leaves the order, and removeAllControl drops the queue")
    func removal() {
        var scheduler = SendScheduler()
        scheduler.markReady(1)
        scheduler.markReady(2)
        scheduler.remove(1)
        #expect(scheduler.next(bulk: { sid in [UInt8(sid)] }) == [2])
        scheduler.enqueueControl([1, 2, 3])
        scheduler.removeAllControl()
        #expect(scheduler.countedControlBytes == 0)
        #expect(scheduler.pendingControlFrames == 0)
    }

    @Test("many control frames keep their order through the internal compaction")
    func manyControlFrames() {
        var scheduler = SendScheduler()
        var expected: [UInt8] = []
        var got: [UInt8] = []
        var random = SeededRandom(seed: 5)
        for index in 0..<10_000 {
            scheduler.enqueueControl([UInt8(truncatingIfNeeded: index)])
            expected.append(UInt8(truncatingIfNeeded: index))
            if random.chance(1, in: 2), let frame = scheduler.next(bulk: { _ in nil }) { got.append(frame[0]) }
        }
        while let frame = scheduler.next(bulk: { _ in nil }) { got.append(frame[0]) }
        #expect(got == expected)
    }
}

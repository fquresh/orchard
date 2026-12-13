import OrchCore
import Testing

@Suite("Simulated wire")
struct SimWireTests {
    private func drain(_ wire: inout SimWire, now: Instant) -> (bytes: [UInt8], pieces: Int, closed: Bool) {
        var bytes: [UInt8] = []
        var pieces = 0
        while let event = wire.read(now: now) {
            switch event {
            case .bytes(let part):
                bytes.append(contentsOf: part)
                pieces += 1
            case .closed:
                return (bytes, pieces, true)
            }
        }
        return (bytes, pieces, false)
    }

    @Test("a wire with no fault gives each write at once and whole")
    func plain() {
        var wire = SimWire()
        wire.write([1, 2, 3], now: .zero)
        #expect(wire.inFlightBytes == 3)
        #expect(wire.nextEventAt == .zero)
        let first = drain(&wire, now: .zero)
        #expect(first.bytes == [1, 2, 3])
        #expect(first.pieces == 1)
        #expect(wire.inFlightBytes == 0)
        wire.close(now: Instant(milliseconds: 5))
        wire.write([9], now: Instant(milliseconds: 5))
        #expect(drain(&wire, now: Instant(milliseconds: 5)).closed)
        #expect(wire.readerSawClose)
        #expect(wire.read(now: Instant(milliseconds: 6)) == nil)
    }

    @Test("split and delay keep the order of the bytes")
    func splitAndDelay() async {
        await forEachSeed(propertySeeds(50)) { seed in self.splitAndDelay(seed: seed) }
    }

    /// One seed of `splitAndDelay`.
    private func splitAndDelay(seed: Int) {
        var wire = SimWire(plan: FaultPlan(seed: UInt64(seed), maxPiece: 7, delayMs: 0...40))
        var sent: [UInt8] = []
        var got: [UInt8] = []
        var pieces = 0
        var now = Instant.zero
        for round in 0..<20 {
            let chunk = (0..<(round * 3 + 1)).map { UInt8(truncatingIfNeeded: sent.count + $0) }
            sent.append(contentsOf: chunk)
            wire.write(chunk, now: now)
            now = now + 10
            let part = drain(&wire, now: now)
            got.append(contentsOf: part.bytes)
            pieces += part.pieces
        }
        while let next = wire.nextEventAt {
            now = max(now, next)
            let part = drain(&wire, now: now)
            got.append(contentsOf: part.bytes)
            pieces += part.pieces
        }
        #expect(got == sent, "seed \(seed)")
        #expect(pieces > 20, "seed \(seed)")
        #expect(wire.inFlightBytes == 0)
    }

    @Test("close at a byte: the reader gets exactly that count of bytes, then the end", arguments: [0, 1, 5, 6, 11])
    func closeAtByte(position: Int) {
        var wire = SimWire(plan: FaultPlan(closeAfterBytes: position))
        wire.write([1, 2, 3, 4, 5, 6], now: .zero)
        wire.write([7, 8, 9, 10, 11, 12], now: .zero)
        let result = drain(&wire, now: .zero)
        #expect(result.bytes == Array((1...12).prefix(position)).map { UInt8($0) })
        #expect(result.closed)
        #expect(!wire.isOpen)
    }

    @Test("stall: later bytes never arrive, no close arrives, and the buffer fills")
    func stall() {
        var wire = SimWire(plan: FaultPlan(stallAfterBytes: 4))
        wire.write([1, 2, 3, 4, 5, 6], now: .zero)
        #expect(wire.isStalled)
        let result = drain(&wire, now: .zero)
        #expect(result.bytes == [1, 2, 3, 4])
        #expect(!result.closed)
        wire.write([7, 8], now: Instant(milliseconds: 1))
        wire.close(now: Instant(milliseconds: 2))
        #expect(wire.read(now: Instant(milliseconds: 1_000_000)) == nil)
        #expect(wire.inFlightBytes == 4)
        #expect(wire.nextEventAt == nil)
    }

    @Test("a slow reader takes a bounded count of bytes in each step")
    func slowReader() {
        var wire = SimWire(plan: FaultPlan(slowReader: .init(bytes: 4, everyMs: 10)))
        wire.write(Array(0..<10), now: .zero)
        #expect(wire.read(now: .zero) == .bytes([0, 1, 2, 3]))
        #expect(wire.read(now: Instant(milliseconds: 9)) == nil)
        #expect(wire.nextEventAt == Instant(milliseconds: 10))
        #expect(wire.read(now: Instant(milliseconds: 10)) == .bytes([4, 5, 6, 7]))
        #expect(wire.read(now: Instant(milliseconds: 20)) == .bytes([8, 9]))
        #expect(wire.inFlightBytes == 0)
        // One read takes the bytes of several writes, as a socket read does.
        wire.write([1, 2, 3], now: Instant(milliseconds: 30))
        wire.write([4, 5, 6], now: Instant(milliseconds: 30))
        wire.close(now: Instant(milliseconds: 30))
        #expect(wire.read(now: Instant(milliseconds: 30)) == .bytes([1, 2, 3, 4]))
        #expect(wire.read(now: Instant(milliseconds: 40)) == .bytes([5, 6]))
        #expect(wire.read(now: Instant(milliseconds: 49)) == nil)
        #expect(wire.read(now: Instant(milliseconds: 50)) == .closed)
    }

    @Test("a random plan is the same for the same seed")
    func randomPlan() {
        #expect(FaultPlan.random(seed: 9) == FaultPlan.random(seed: 9))
        let plans = (0..<200).map { FaultPlan.random(seed: UInt64($0)) }
        #expect(plans.contains { $0.closeAfterBytes != nil })
        #expect(plans.contains { $0.stallAfterBytes != nil })
        #expect(plans.contains { $0.slowReader != nil })
        #expect(plans.contains { $0.maxPiece != nil })
        #expect(plans.contains { !$0.breaksLink })
    }
}

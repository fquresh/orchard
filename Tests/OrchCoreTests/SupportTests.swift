import OrchCore
import Testing

@Suite("Utilities")
struct SupportTests {
    @Test("ORCH_SEEDS sets the seed count of a property test, and the default stays without it")
    func seedCountFromEnvironment() {
        #expect(propertySeeds(300, environment: [:]) == 0..<300)
        #expect(propertySeeds(300, environment: ["ORCH_SEEDS": ""]) == 0..<300)
        #expect(propertySeeds(300, environment: ["ORCH_SEEDS": "5000"]) == 0..<5000)
        #expect(propertySeeds(300, environment: ["ORCH_SEEDS": "1"]) == 0..<1)
    }

    @Test("the ring buffer drops the oldest element when it is full")
    func ringBufferDropsOldest() {
        var buffer = RingBuffer<Int>(capacity: 3)
        #expect(buffer.isEmpty)
        #expect({ buffer.append(contentsOf: [1, 2, 3, 4, 5]) }() == 2)
        #expect(buffer.count == 3)
        #expect(buffer.baseIndex == 2)
        #expect(Array(buffer) == [3, 4, 5])
        #expect(buffer.first == 3)
        #expect(buffer.last == 5)
        #expect(buffer.element(atStableIndex: 1) == nil)
        #expect(buffer.element(atStableIndex: 2) == 3)
        #expect(buffer.element(atStableIndex: 4) == 5)
        #expect(buffer.element(atStableIndex: 5) == nil)
        var roomy = RingBuffer<Int>(capacity: 2)
        let droppedOne = roomy.append(1)
        #expect(!droppedOne)
    }

    @Test("the ring buffer keeps stable indexes after removeAll, and a capacity below 1 becomes 1")
    func ringBufferEdges() {
        var buffer = RingBuffer<String>(capacity: 2)
        buffer.append(contentsOf: ["a", "b", "c"])
        buffer.removeAll()
        #expect(buffer.isEmpty)
        #expect(buffer.baseIndex == 3)
        buffer.append("d")
        #expect(buffer.element(atStableIndex: 3) == "d")
        var tiny = RingBuffer<Int>(capacity: 0)
        #expect(tiny.capacity == 1)
        tiny.append(contentsOf: [1, 2])
        #expect(Array(tiny) == [2])
    }

    @Test("the ring buffer equals a simple model for random input")
    func ringBufferModel() async {
        await forEachSeed(propertySeeds(50)) { seed in self.ringBufferModel(seed: seed) }
    }

    /// One seed of `ringBufferModel`.
    private func ringBufferModel(seed: Int) {
        var random = SeededRandom(seed: UInt64(seed))
        let capacity = random.next(in: 1...9)
        var buffer = RingBuffer<Int>(capacity: capacity)
        var model: [Int] = []
        for value in 0..<random.next(in: 0...60) {
            buffer.append(value)
            model.append(value)
            #expect(Array(buffer) == Array(model.suffix(capacity)), "seed \(seed)")
            #expect(buffer.baseIndex == max(0, model.count - capacity), "seed \(seed)")
        }
    }

    @Test("the line splitter gives the same lines for each split of the bytes")
    func lineSplitterSplits() {
        let text = "first\nsecond\r\n\nfourth caf\u{E9} \u{1F600}\nlast"
        let bytes = Array(text.utf8)
        var whole = LineSplitter()
        var expected = whole.append(bytes)
        if let rest = whole.flush() { expected.append(rest) }
        #expect(expected.map(\.text) == ["first", "second", "", "fourth caf\u{E9} \u{1F600}", "last"])
        for cut in 0...bytes.count {
            var splitter = LineSplitter()
            var lines = splitter.append(bytes[..<cut])
            lines.append(contentsOf: splitter.append(bytes[cut...]))
            if let rest = splitter.flush() { lines.append(rest) }
            #expect(lines == expected, "cut at \(cut)")
        }
    }

    @Test("the line splitter cuts a long line and drops its rest")
    func lineSplitterLimit() {
        var splitter = LineSplitter(maxLineBytes: 4)
        let lines = splitter.append(Array("abcdefgh\nxy\n1234\n".utf8))
        #expect(lines == [
            LineSplitter.Line(text: "abcd", truncated: true), LineSplitter.Line(text: "xy"),
            LineSplitter.Line(text: "1234", truncated: true),
        ])
        #expect(splitter.pendingByteCount == 0)
        // A flood with no line end keeps the memory bounded.
        var flood = LineSplitter(maxLineBytes: 8)
        for _ in 0..<1_000 { _ = flood.append([UInt8](repeating: 0x41, count: 100)) }
        #expect(flood.pendingByteCount == 0)
        #expect(flood.flush() == nil)
    }

    @Test("the line splitter replaces bytes that are not UTF-8")
    func lineSplitterBadUTF8() {
        var splitter = LineSplitter()
        #expect(splitter.append([0x61, 0xFF, 0x62, 0x0A]).map(\.text) == ["a\u{FFFD}b"])
        #expect(splitter.flush() == nil)
    }

    @Test("the seeded random source repeats its sequence")
    func seededRandom() {
        var a = SeededRandom(seed: 42)
        var b = SeededRandom(seed: 42)
        var c = SeededRandom(seed: 43)
        let first = (0..<8).map { _ in a.next() }
        #expect(first == (0..<8).map { _ in b.next() })
        #expect(first != (0..<8).map { _ in c.next() })
        // The first values of SplitMix64 for the seed 0.
        var zero = SeededRandom(seed: 0)
        #expect({ zero.next() }() == 0xE220_A839_7B1D_CDAF)
        #expect({ zero.next() }() == 0x6E78_9E6A_A1B9_65F4)
        for _ in 0..<1_000 {
            #expect({ a.next(below: 7) }() < 7)
            #expect((3...5).contains({ a.next(in: 3...5) }()))
        }
        #expect({ a.next(below: 0) }() == 0)
        #expect({ a.next(in: 4...4) }() == 4)
        let uuid = a.uuidString()
        #expect(uuid.count == 36)
        #expect(Array(uuid)[14] == "4")
        #expect(uuid != a.uuidString())
    }

    @Test("instant arithmetic saturates")
    func instant() {
        #expect(Instant(milliseconds: 5) + 10 == Instant(milliseconds: 15))
        #expect(Instant(milliseconds: 15) - Instant(milliseconds: 5) == 10)
        #expect(Instant(milliseconds: .max) + 1 == Instant(milliseconds: .max))
        #expect(Instant(milliseconds: .min) - Instant(milliseconds: 1) == .min)
        #expect(Instant.zero < Instant(milliseconds: 1))
    }
}

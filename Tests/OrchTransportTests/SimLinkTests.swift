import OrchCore
import OrchTransport
import Testing

/// Reads a link to its end and returns each byte.
private func drain(_ link: SimLink) async -> [UInt8] {
    var all: [UInt8] = []
    for await bytes in link.inbound { all.append(contentsOf: bytes) }
    return all
}

@Suite("Simulated link")
struct SimLinkTests {
    @Test("ORCH_SEEDS sets the seed count of a property test, and the default stays without it")
    func seedCountFromEnvironment() {
        #expect(propertySeeds(300, environment: [:]) == 0..<300)
        #expect(propertySeeds(300, environment: ["ORCH_SEEDS": ""]) == 0..<300)
        #expect(propertySeeds(300, environment: ["ORCH_SEEDS": "5000"]) == 0..<5000)
        #expect(propertySeeds(300, environment: ["ORCH_SEEDS": "1"]) == 0..<1)
    }

    @Test("bytes arrive in order in both directions, and a close ends the other end")
    func pair() async throws {
        let (a, b) = SimLink.pair()
        try await a.send([1, 2, 3])
        try await b.send([9, 8])
        #expect(await b.receive() == [1, 2, 3])
        #expect(await a.receive() == [9, 8])
        try await a.send([4])
        await a.close()
        #expect(await b.receive() == [4])
        #expect(await b.receive() == nil)
        // The end that closed reads nothing more and writes nothing more.
        #expect(await a.receive() == nil)
        await #expect(throws: LinkError.closed) { try await a.send([5]) }
        await #expect(throws: LinkError.closed) { try await b.send([6]) }
        await a.close()
    }

    @Test("split and delay keep each byte and the order", arguments: propertySeeds(8))
    func splitAndDelay(seed: Int) async throws {
        let plan = FaultPlan(seed: UInt64(seed), maxPiece: 7, delayMs: 0...3)
        let (a, b) = SimLink.pair(aToB: plan)
        let text = terminalBytes(from: UInt64(seed) * 1_000, count: 600)
        let reader = Task { await drain(b) }
        var pieces = 0
        for start in stride(from: 0, to: text.count, by: 100) {
            try await a.send(Array(text[start..<(start + 100)]))
            pieces += 1
        }
        await a.close()
        #expect(await reader.value == text)
        #expect(pieces == 6)
    }

    @Test("a close at a chosen byte gives exactly that count of bytes, then the end on both ends")
    func closeAtByte() async throws {
        let (a, b) = SimLink.pair(aToB: FaultPlan(closeAfterBytes: 250))
        let reader = Task { await drain(b) }
        try await a.send([UInt8](repeating: 1, count: 200))
        // The link breaks inside this write. The writer sees it at the next write.
        try await a.send([UInt8](repeating: 2, count: 200))
        await #expect(throws: LinkError.closed) { try await a.send([3]) }
        let got = await reader.value
        #expect(got.count == 250)
        #expect(got.suffix(50) == [UInt8](repeating: 2, count: 50))
        #expect(await a.receive() == nil)
    }

    @Test("a stall is a half-open link: no byte and no end arrive, and the writer waits when the buffers are full")
    func stall() async throws {
        let (a, b) = SimLink.pair(aToB: FaultPlan(stallAfterBytes: 100), capacity: 1_000)
        try await a.send([UInt8](repeating: 1, count: 300))
        #expect(await b.receive() == [UInt8](repeating: 1, count: 100))
        let progress = Progress()
        let reader = Task {
            let bytes = await b.receive()
            await progress.note("read")
            return bytes
        }
        let writer = Task {
            // 200 bytes are in the stalled link. These writes fill it to its capacity, then one write waits.
            do {
                for _ in 0..<10 { try await a.send([UInt8](repeating: 2, count: 200)) }
                await progress.note("wrote all")
            } catch {
                await progress.note("write failed")
            }
        }
        // A bounded wait with no event to wait for: the test checks that nothing occurs in 100 ms.
        try await Task.sleep(for: .milliseconds(100))
        #expect(await progress.notes.isEmpty)
        // The owner of each end closes it, as a session does after the dead time.
        await a.close()
        await b.close()
        await writer.value
        #expect(await reader.value == nil)
        #expect(await progress.notes.sorted() == ["read", "write failed"])
    }

    @Test("a send waits while the reader takes nothing: back pressure")
    func backPressure() async throws {
        let (a, b) = SimLink.pair(capacity: 1_000)
        let progress = Progress()
        let writer = Task {
            for index in 0..<5 {
                try await a.send([UInt8](repeating: UInt8(index), count: 600))
                await progress.note("write \(index)")
            }
        }
        // 2 writes fit below the capacity of 1,000 bytes. The third write waits for the reader.
        await waitUntil("two writes are done") { await progress.notes.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await progress.notes == ["write 0", "write 1"])
        var total = 0
        while total < 3_000, let bytes = await b.receive() { total += bytes.count }
        try await writer.value
        #expect(total == 3_000)
        #expect(await progress.notes.count == 5)
        await a.close()
    }

    @Test("a slow reader gets a bounded count of bytes in each read")
    func slowReader() async throws {
        let (a, b) = SimLink.pair(aToB: FaultPlan(slowReader: .init(bytes: 100, everyMs: 5)))
        try await a.send([UInt8](repeating: 7, count: 450))
        await a.close()
        var sizes: [Int] = []
        let clock = ContinuousClock()
        let start = clock.now
        for await bytes in b.inbound { sizes.append(bytes.count) }
        #expect(sizes == [100, 100, 100, 100, 50])
        // 4 waits of 5 ms are between the 5 reads, and one more before the end.
        #expect(clock.now - start >= .milliseconds(20))
    }

    @Test("the simulated network gives each dial a new link, and refuses when no listener is present")
    func network() async throws {
        let network = SimNetwork()
        let connector = network.connector
        let listener = network.listener
        let client = try await connector.connect()
        var accepts = listener.connections.makeAsyncIterator()
        let server = try #require(await accepts.next())
        #expect(server.peer == .unix)
        try await client.send([1, 2])
        #expect(await server.link.receive() == [1, 2])
        #expect(await network.connectionCount == 1)
        await network.cutLinks()
        #expect(await server.link.receive() == nil)
        await network.setListening(false)
        await #expect(throws: LinkError.self) { _ = try await connector.connect() }
        await listener.close()
        #expect(await accepts.next() == nil)
    }
}

/// Notes of concurrent test tasks, in order.
actor Progress {
    private(set) var notes: [String] = []

    func note(_ text: String) {
        notes.append(text)
    }
}

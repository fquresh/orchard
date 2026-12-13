import Foundation
import OrchCore
import OrchTransport
import Synchronization
import Testing

/// One switch that stops each `FreezableLink`, as `SIGSTOP` stops a daemon process.
///
/// A stopped process reads nothing, writes nothing and closes nothing. Its sockets stay open.
actor Freezer {
    private var frozen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func freeze() {
        frozen = true
    }

    func thaw() {
        frozen = false
        let current = waiters
        waiters = []
        for waiter in current { waiter.resume() }
    }

    /// Returns at once when not frozen. Else it waits for `thaw`.
    func pass() async {
        guard frozen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// A link of the daemon that a `Freezer` can stop. Each call waits while the freezer is frozen.
final class FreezableLink: Link {
    let inner: any Link
    let freezer: Freezer

    init(_ inner: any Link, freezer: Freezer) {
        self.inner = inner
        self.freezer = freezer
    }

    func send(_ bytes: [UInt8]) async throws(LinkError) {
        await freezer.pass()
        try await inner.send(bytes)
    }

    func receive() async -> [UInt8]? {
        let bytes = await inner.receive()
        await freezer.pass()
        return bytes
    }

    func close() async {
        await freezer.pass()
        await inner.close()
    }
}

/// A listener whose links a `Freezer` can stop.
final class FreezableListener: LinkListener {
    let connections: AsyncStream<AcceptedLink>
    private let inner: any LinkListener
    private let task: Task<Void, Never>

    init(_ inner: any LinkListener, freezer: Freezer) {
        let (stream, continuation) = AsyncStream<AcceptedLink>.makeStream()
        connections = stream
        self.inner = inner
        task = Task {
            for await accepted in inner.connections {
                continuation.yield(AcceptedLink(link: FreezableLink(accepted.link, freezer: freezer), peer: accepted.peer))
            }
            continuation.finish()
        }
    }

    func close() async {
        await inner.close()
        await task.value
    }
}

/// Each status of a client with the time of its arrival.
actor StatusLog {
    private(set) var entries: [(at: ContinuousClock.Instant, status: LinkStatus)] = []

    func add(_ status: LinkStatus) {
        entries.append((ContinuousClock.now, status))
    }

    /// The time of the first status after `start` that matches.
    func firstTime(after start: ContinuousClock.Instant, where match: (LinkStatus) -> Bool) -> ContinuousClock.Instant? {
        entries.first { $0.at >= start && match($0.status) }?.at
    }

    func contains(_ match: (LinkStatus) -> Bool) -> Bool {
        entries.contains { match($0.status) }
    }
}

func recordStatuses(of client: DaemonClient, into log: StatusLog) async -> Task<Void, Never> {
    let updates = await client.statusUpdates()
    return Task {
        for await status in updates { await log.add(status) }
    }
}

/// Small liveness values, so that a loss shows in a few hundred ms. A real link uses `Timing.standard`.
func fastTiming() -> Timing {
    var timing = Timing.standard
    timing.pingInterval = 100
    timing.staleAfter = 200
    timing.deadAfter = 300
    timing.handshakeTimeout = 300
    timing.connectTimeout = 1_000
    timing.suspectTimeout = 200
    timing.commandAckTimeout = 300
    timing.backoffBase = 20
    timing.backoffCap = 200
    timing.closeFlush = 100
    return timing
}

func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
}

/// The value at a rank of sorted samples, for example 0.95 for the 95th percentile.
func percentile(_ sorted: [Double], _ rank: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let index = min(sorted.count - 1, Int((Double(sorted.count) * rank).rounded(.up)) - 1)
    return sorted[max(0, index)]
}

@Suite("Drivers under faults")
struct DriverFaultTests {
    @Test("a stopped server leads the client to stale, then to dead within the bound, then a handshake timeout",
        arguments: Transport.allCases)
    func stoppedServer(transport: Transport) async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        let timing = fastTiming()
        let daemon = TestDaemon(timing: timing)
        let (listener, connector) = try await transport.listen(in: directory)
        let freezer = Freezer()
        await daemon.server.serve(FreezableListener(listener, freezer: freezer))
        await daemon.server.publish([agentPut("auth-fixes")])

        let client = testClient(connector, timing: timing)
        let log = StatusLog()
        let recorder = await recordStatuses(of: client, into: log)
        await client.start()
        await waitUntil("the link is live") { await client.status.state == .live }

        let stoppedAt = ContinuousClock.now
        await freezer.freeze()
        await waitUntil("the client finds the link dead") {
            await log.contains { $0.lastEnd == .heartbeatTimeout }
        }
        let staleAt = try #require(await log.firstTime(after: stoppedAt) { $0.state == .stale })
        let deadAt = try #require(await log.firstTime(after: stoppedAt) { $0.lastEnd == .heartbeatTimeout })
        let staleMs = milliseconds(staleAt - stoppedAt)
        let deadMs = milliseconds(deadAt - stoppedAt)
        print("stopped server (\(transport)): stale after \(Int(staleMs)) ms, dead after \(Int(deadMs)) ms")
        // The last frame arrived at most one ping interval before the stop. Timer slack is a few ms.
        #expect(staleAt < deadAt)
        #expect(deadMs >= Double(timing.deadAfter - timing.pingInterval) - 20)
        #expect(deadMs <= Double(timing.deadAfter) + 250)

        // The stopped process still accepts in the kernel, but it sends no welcome.
        await waitUntil("the next dial ends with a handshake timeout") {
            await log.contains { $0.lastEnd == .handshakeTimeout }
        }

        // The process runs again: the client comes back with the same replica.
        await freezer.thaw()
        await daemon.server.publish([agentPut("api-tests")])
        await waitUntil("the link is live again") { await client.status.state == .live }
        await waitUntil("the replica equals the store") {
            await client.replica.allEntities == daemon.server.store.allEntities
        }

        await client.stop()
        recorder.cancel()
        await daemon.server.shutdown()
    }

    @Test("a control round trip stays below 100 ms at the 95th percentile while one stream floods",
        arguments: Transport.allCases)
    func flood(transport: Transport) async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        // The standard limits: the credit window of a stream is 65,536 bytes.
        let daemon = TestDaemon()
        #expect(Limits.standard.window == 65_536)
        let (listener, connector) = try await transport.listen(in: directory)
        await daemon.server.serve(listener)
        let client = testClient(connector)
        await client.start()
        await waitUntil("the link is live") { await client.status.state == .live }

        let stream = await client.openStream(
            StreamRequest(kind: .term, target: agentKey("auth-fixes"), cols: 80, rows: 24, mode: .readWrite))
        let view = ViewLog()
        let viewTask = runView(stream, log: view)
        await waitUntil("the first snapshot is complete") { await view.snapshots == 1 }
        let name = try #require(await view.info?.stream)
        let terminals = daemon.terminals
        let flooder = Task {
            while !Task.isCancelled { await terminals.emit(name, count: 16_384) }
        }
        await waitUntil("the flood reaches the view") { await view.bytesSeen > 1_000_000 }

        let samplesCount = 200
        var samples: [Double] = []
        let before = await view.bytesSeen
        let resetsBefore = await view.resets
        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<samplesCount {
            let sent = clock.now
            let outcome = try await client.send(Command(action: "test.ping", target: nil))
            samples.append(milliseconds(clock.now - sent))
            #expect(outcome.status == .ok)
        }
        let elapsed = milliseconds(clock.now - start)
        let flooded = await view.bytesSeen - before
        let resets = await view.resets - resetsBefore
        flooder.cancel()
        await flooder.value

        samples.sort()
        let p50 = percentile(samples, 0.5)
        let p95 = percentile(samples, 0.95)
        let rate = Double(flooded) / elapsed / 1_000
        print(
            "flood (\(transport)): \(samplesCount) commands, p50 \(String(format: "%.2f", p50)) ms, "
                + "p95 \(String(format: "%.2f", p95)) ms, max \(String(format: "%.2f", samples.last ?? 0)) ms; "
                + "stream \(flooded) bytes in \(Int(elapsed)) ms (\(String(format: "%.1f", rate)) MB/s, \(resets) snapshots)")
        #expect(p95 < 100)
        // The stream flooded during each measurement: it moved more than 1 MB.
        #expect(flooded > 1_000_000)
        #expect(await view.contentFaults == 0)

        await stream.close()
        await viewTask.value
        await client.stop()
        await daemon.server.shutdown()
    }

    @Test("four clients, one slow: the other three stay current, and the slow one catches up after its resync")
    func fourClientsOneSlow() async throws {
        var limits = Limits.standard
        // A small queue for each client, so that the slow client passes it in a short test.
        limits.controlQueue = 262_144
        let daemon = TestDaemon(limits: limits)
        // Connection 0 is the slow client: it reads 4,096 bytes each 10 ms, 400 KB/s.
        let network = SimNetwork { connection in
            connection == 0 ? (.none, FaultPlan(slowReader: .init(bytes: 4_096, everyMs: 10))) : (.none, .none)
        }
        await daemon.server.serve(network.listener)

        let slow = testClient(network.connector, instance: "app-slow", limits: limits)
        let slowLog = StatusLog()
        let recorder = await recordStatuses(of: slow, into: slowLog)
        await slow.start()
        await waitUntil("the slow client is live") { await slow.status.state == .live }
        var fast: [DaemonClient] = []
        for index in 0..<3 {
            let client = testClient(network.connector, instance: "app-\(index)", limits: limits)
            await client.start()
            fast.append(client)
        }
        for client in fast { await waitUntil("a fast client is live") { await client.status.state == .live } }
        #expect(await daemon.server.clientCount == 4)

        // 400 transactions of about 2 KB: 800 KB, 2 s of reading for the slow client.
        let padding = String(repeating: "x", count: 2_000)
        var worstLagMs = 0.0
        for group in 0..<8 {
            for index in 0..<50 {
                let number = group * 50 + index
                await daemon.server.publish([agentPut("agent-\(number % 20)", "\(number) \(padding)")])
            }
            let seq = await daemon.server.store.head
            let published = ContinuousClock.now
            for client in fast {
                await waitUntil("a fast client has each change", bound: .seconds(5)) {
                    await client.replica.cursor?.seq == seq
                }
            }
            worstLagMs = max(worstLagMs, milliseconds(ContinuousClock.now - published))
        }
        print("four clients: the three fast clients were current at most \(Int(worstLagMs)) ms after each group")
        for client in fast { #expect(await client.replica.allEntities == daemon.server.store.allEntities) }

        // The daemon closed the slow client at its queue limit. It dialed again and resynced.
        await waitUntil("the slow client has each change") {
            await slow.replica.allEntities == daemon.server.store.allEntities
        }
        #expect(await slowLog.contains { status in
            if case .bye(let bye)? = status.lastEnd { return bye.code == .slowConsumer }
            return false
        })
        #expect(daemon.logs.all.contains { $0.contains("reads too slowly") })

        for client in fast { await client.stop() }
        await slow.stop()
        recorder.cancel()
        await daemon.server.shutdown()
    }

    @Test("with random link faults the drivers converge, and a handler never runs two times", arguments: propertySeeds(16))
    func randomFaults(seed: Int) async throws {
        let timing = fastTiming()
        let daemon = TestDaemon(timing: timing)
        // The first 6 connections get random faults in each direction. Later connections are clean, so the test ends.
        let network = SimNetwork { connection in
            guard connection < 6 else { return (.none, .none) }
            func plan(_ salt: UInt64) -> FaultPlan {
                var plan = FaultPlan.random(seed: UInt64(seed) &* 1_000 &+ UInt64(connection) &* 2 &+ salt, maxOffset: 4_000)
                // Real time: delays stay short, so that the test stays short.
                plan.delayMs = 0...min(plan.delayMs.upperBound, 20)
                if var reader = plan.slowReader {
                    reader.everyMs = min(reader.everyMs, 5)
                    plan.slowReader = reader
                }
                return plan
            }
            return (plan(0), plan(1))
        }
        await daemon.server.serve(network.listener)
        let client = testClient(network.connector, timing: timing)
        await client.start()
        await waitUntil("the first link is live") { await client.status.state == .live }

        // The daemon publishes while the client sends commands.
        let server = daemon.server
        let publisher = Task {
            for number in 0..<60 {
                await server.publish([agentPut("agent-\(number % 7)", "step \(number)")])
                if number % 10 == 0 { await server.publish([.delete(agentKey("agent-\(number % 7)"))]) }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        var outcomes: [CommandStatus: Int] = [:]
        var notSent = 0
        for _ in 0..<20 {
            do {
                let outcome = try await client.send(Command(action: CommandAction.agentApprove, target: agentKey("agent-1")))
                outcomes[outcome.status, default: 0] += 1
            } catch {
                notSent += 1
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        await publisher.value

        await waitUntil("the replica equals the store") {
            let live = await client.status.state == .live
            let current = await client.replica.allEntities == daemon.server.store.allEntities
            return live && current
        }
        let runs = await daemon.commands.runs
        #expect(runs.values.allSatisfy { $0 == 1 }, "a handler ran two times, seed \(seed)")
        let connections = await network.connectionCount
        print("driver faults, seed \(seed): \(connections) connections, outcomes \(outcomes), not sent \(notSent)")

        await client.stop()
        await daemon.server.shutdown()
    }
}

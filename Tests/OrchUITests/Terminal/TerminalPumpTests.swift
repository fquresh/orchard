// The pump: order, the slice budget, the credit report, clear and stop. A fake clock and a manual scheduler drive it.
import Testing

@testable import OrchUI

/// The total of the byte counts that a pump reported as consumed.
@MainActor
final class ConsumedLog {
    private(set) var total = 0
    private(set) var calls = 0
    func add(_ count: Int) {
        total += count
        calls += 1
    }
}

/// A pump with a fake clock, a manual scheduler and a recording sink.
@MainActor
final class PumpRig {
    let clock = FakeClock()
    let scheduler = ManualScheduler()
    let sink = RecordingSink()
    let log = ConsumedLog()
    let pump: TerminalPump

    init(nanosPerByte: UInt64 = 0) {
        sink.clock = clock
        sink.nanosPerByte = nanosPerByte
        let clock = clock, scheduler = scheduler, sink = sink, log = log
        pump = TerminalPump(
            feed: { sink.feed($0) }, consumed: { log.add($0) }, now: { clock.now() },
            schedule: { scheduler.schedule($0, $1) })
    }
}

@MainActor
@Suite("Terminal pump")
struct TerminalPumpTests {
    @Test("the bytes arrive in order and each byte is reported one time")
    func orderAndCredit() {
        let rig = PumpRig()
        let first = Array(0..<200).map { UInt8($0) }
        let second = Array(repeating: UInt8(7), count: 50_000)
        rig.pump.enqueue(first)
        rig.pump.enqueue(second)
        _ = rig.scheduler.runAll()
        #expect(rig.sink.received == first + second)
        #expect(rig.log.total == first.count + second.count)
        #expect(rig.pump.pendingBytes == 0)
    }

    @Test("two enqueues in one turn schedule one slice")
    func oneSlicePending() {
        let rig = PumpRig()
        rig.pump.enqueue([1, 2, 3])
        rig.pump.enqueue([4, 5, 6])
        #expect(rig.scheduler.pending.count == 1)
        #expect(rig.scheduler.pending.first?.delay == 0)
    }

    @Test("an empty chunk changes nothing")
    func emptyChunk() {
        let rig = PumpRig()
        rig.pump.enqueue([])
        #expect(rig.scheduler.pending.isEmpty)
        #expect(rig.pump.stats.slices == 0)
    }

    @Test("a slice stays near its time budget and the next slice waits for the gap")
    func sliceBudget() {
        // 50 ns for each byte is 20 MB/s, the measured speed of the parser.
        let rig = PumpRig(nanosPerByte: 50)
        let total = 4 * 1_048_576
        rig.pump.enqueue(syntheticOutput(bytes: total))
        let delays = rig.scheduler.runAll()
        let oneFeed = UInt64(TerminalPump.maxFeedBytes) * 50
        #expect(rig.pump.stats.maxSliceNanos <= TerminalPump.sliceBudgetNanos + oneFeed)
        #expect(rig.pump.stats.maxFeedNanos <= oneFeed)
        // The first slice has no delay. Each other slice follows the gap.
        #expect(delays.first == 0)
        #expect(delays.dropFirst().allSatisfy { $0 == TerminalPump.gapNanos })
        #expect(rig.pump.stats.slices > 40)
        #expect(rig.pump.stats.bytesFed == total)
        #expect(rig.log.total == total)
    }

    @Test("a call to the parser never exceeds the largest size")
    func chunkSize() {
        let rig = PumpRig()
        rig.pump.enqueue(Array(repeating: 1, count: 100_000))
        _ = rig.scheduler.runAll()
        #expect(rig.sink.largestFeed <= TerminalPump.maxFeedBytes)
        #expect(rig.sink.received.count == 100_000)
    }

    @Test("a slow parser gets short calls, so one call stays near its target time")
    func slowParser() {
        // 1,000 ns for each byte is 1 MB/s, about the speed of a debug build of the parser.
        let rig = PumpRig(nanosPerByte: 1_000)
        rig.pump.enqueue(syntheticOutput(bytes: 200_000))
        _ = rig.scheduler.runAll()
        let target = TerminalPump.targetFeedNanos
        // Only the first call, before the speed is known, may pass the target by the size of the first call.
        let firstCall = UInt64(TerminalPump.initialFeedBytes) * 1_000
        #expect(rig.pump.stats.maxFeedNanos <= max(firstCall, target + target / 2))
        #expect(rig.pump.stats.maxSliceNanos <= TerminalPump.sliceBudgetNanos + max(firstCall, target + target / 2))
        #expect(rig.log.total == 200_000)
    }

    @Test("a fast parser gets calls up to the largest size")
    func fastParser() {
        let rig = PumpRig(nanosPerByte: 10)
        rig.pump.enqueue(syntheticOutput(bytes: 400_000))
        _ = rig.scheduler.runAll()
        #expect(rig.sink.largestFeed == TerminalPump.maxFeedBytes)
    }

    @Test("clear drops the waiting bytes and reports them, so the credit returns")
    func clearReports() {
        let rig = PumpRig(nanosPerByte: 50)
        rig.pump.enqueue(Array(repeating: 1, count: 300_000))
        rig.scheduler.runNext()
        let fed = rig.log.total
        #expect(fed > 0 && fed < 300_000)
        rig.pump.clear()
        #expect(rig.log.total == 300_000)
        #expect(rig.pump.pendingBytes == 0)
        // The slice that was due finds no bytes. New bytes still work.
        _ = rig.scheduler.runAll()
        rig.pump.enqueue([9, 9])
        _ = rig.scheduler.runAll()
        #expect(rig.log.total == 300_002)
    }

    @Test("stop reports the waiting bytes and takes no more bytes")
    func stopEnds() {
        let rig = PumpRig(nanosPerByte: 50)
        rig.pump.enqueue(Array(repeating: 1, count: 300_000))
        rig.scheduler.runNext()
        rig.pump.stop()
        #expect(rig.log.total == 300_000)
        rig.pump.enqueue([1])
        _ = rig.scheduler.runAll()
        #expect(rig.log.total == 300_000)
        rig.pump.stop()
        #expect(rig.log.total == 300_000)
    }
}

@Suite("Terminal byte queue")
struct TerminalByteQueueTests {
    @Test("take returns the bytes in order and never crosses a chunk")
    func order() {
        var queue = TerminalByteQueue()
        queue.append([1, 2, 3, 4, 5])
        queue.append([6, 7])
        #expect(queue.count == 7)
        #expect(Array(queue.take(limit: 2)) == [1, 2])
        #expect(Array(queue.take(limit: 10)) == [3, 4, 5])
        #expect(Array(queue.take(limit: 10)) == [6, 7])
        #expect(queue.isEmpty)
        #expect(queue.take(limit: 10).isEmpty)
    }

    @Test("a limit of zero or less takes nothing")
    func zeroLimit() {
        var queue = TerminalByteQueue()
        queue.append([1])
        #expect(queue.take(limit: 0).isEmpty)
        #expect(queue.take(limit: -3).isEmpty)
        #expect(queue.count == 1)
    }

    @Test("removeAll returns the count and an empty chunk is ignored")
    func removeAll() {
        var queue = TerminalByteQueue()
        queue.append([])
        queue.append([1, 2, 3])
        _ = queue.take(limit: 1)
        #expect(queue.removeAll() == 2)
        #expect(queue.isEmpty)
        queue.append([4])
        #expect(Array(queue.take(limit: 5)) == [4])
    }

    @Test("many small chunks keep their order across a compaction")
    func manyChunks() {
        var queue = TerminalByteQueue()
        for index in 0..<1_000 { queue.append([UInt8(index % 251)]) }
        var out: [UInt8] = []
        while !queue.isEmpty { out.append(contentsOf: queue.take(limit: 1)) }
        #expect(out == (0..<1_000).map { UInt8($0 % 251) })
    }
}

// The timeline data: the line parser, the feed, the ring buffer of the view, the stick-to-bottom rule,
// the controller with a fake table, and a burst of 50,000 lines with a bounded memory.
import Foundation
import OrchCore
import Synchronization
import Testing

@testable import OrchUI

/// One timeline line as the stream sends it, with its line end.
private func wireLine(_ index: Int, text: String? = nil) -> String {
    let body = text ?? "Edit Sources/App/Module\(index % 97).swift: line \(index)"
    return "{\"ts_ms\":\(FleetFixtures.nowMs + Int64(index)),\"kind\":\"Edit\",\"text\":\"\(body)\"}\n"
}

private func parse(_ text: String) -> TimelineEntry {
    TimelineEntry.parse(LineSplitter.Line(text: text))
}

/// A table that records what the controller asks.
@MainActor
private final class FakeTable: TimelineTableDriver {
    var changes: [TimelineBuffer.Change] = []
    var follows: [Bool] = []
    var scrolls = 0
    /// `true` models a table on screen with a display link: the controller waits for the frame.
    var hasDisplayFrame = true
    var frameRequests = 0

    func apply(_ change: TimelineBuffer.Change, isFollowing: Bool) {
        changes.append(change)
        follows.append(isFollowing)
    }

    func requestFrame() -> Bool {
        frameRequests += 1
        return hasDisplayFrame
    }

    func scrollToEnd() { scrolls += 1 }
}

/// A source that records each open and close.
@MainActor
private final class RecordingSource: TimelineSource {
    var opened: [AgentKey] = []
    var closed: [TimelineToken] = []
    private var next: UInt64 = 0

    func openTimeline(for key: AgentKey, into feed: TimelineFeed) -> TimelineToken {
        next += 1
        opened.append(key)
        feed.append(entries: [TimelineEntry(kind: "Text", text: "first line of \(key.id)")])
        return TimelineToken(rawValue: next)
    }

    func closeTimeline(_ token: TimelineToken) { closed.append(token) }
}

@Suite("Timeline")
struct TimelineTests {
    /// The cut adds "..." after the limit.
    let cutMark = 3

    // MARK: Parser

    @Test("a JSON line gives the time, the kind and the text")
    func parseObject() {
        let entry = parse(#"{"ts_ms":1772469120000,"kind":"Bash","text":"swift build","extra":{"a":[1,2]}}"#)
        #expect(entry == TimelineEntry(tsMs: 1_772_469_120_000, kind: "Bash", text: "swift build"))
    }

    @Test("a line with no kind or text has defaults, and `summary` replaces `text`")
    func parseDefaults() {
        #expect(parse(#"{"summary":"Read 3 files"}"#) == TimelineEntry(kind: "event", text: "Read 3 files"))
        #expect(parse(#"{"kind":""}"#) == TimelineEntry(kind: "event", text: ""))
        // A field with a wrong type is ignored.
        #expect(parse(#"{"ts_ms":"soon","kind":7,"text":"x"}"#) == TimelineEntry(kind: "event", text: "x"))
    }

    @Test("a line that is not a JSON object shows as raw text", arguments: ["plain text", "[1,2,3]", "\"a string\"", "{\"kind\":"])
    func parseRaw(_ line: String) {
        let entry = parse(line)
        #expect(entry.kind == TimelineEntry.rawKind)
        #expect(entry.text == line)
        #expect(entry.tsMs == nil)
    }

    @Test("deep JSON is raw text, and the parser does not recurse without a bound")
    func parseDeep() {
        let deep = String(repeating: "[", count: 10_000) + String(repeating: "]", count: 10_000)
        let entry = parse("{\"kind\":\"Bash\",\"text\":\(deep)}")
        #expect(entry.kind == TimelineEntry.rawKind)
        #expect(entry.text.unicodeScalars.count <= TimelineEntry.maxTextLength + cutMark)
    }

    @Test("the text and the kind are cut to one line with a bound")
    func parseCut() {
        let long = String(repeating: "x", count: 5_000)
        let entry = parse("{\"kind\":\"\(long)\",\"text\":\"first\\nsecond \(long)\"}")
        #expect(entry.kind.unicodeScalars.count <= TimelineEntry.maxKindLength + cutMark)
        #expect(entry.kind.hasSuffix("..."))
        #expect(entry.text == "first")
        let wide = parse("{\"text\":\"\(String(repeating: "界", count: 5_000))\"}")
        #expect(wide.text.unicodeScalars.count <= TimelineEntry.maxTextLength + cutMark)
        #expect(wide.byteCount <= TimelineEntry.maxByteCount)
    }

    // MARK: Feed

    @Test("the feed joins bytes that end inside a line")
    func feedSplitsLines() {
        let feed = TimelineFeed(capacity: 10)
        let bytes = Array((wireLine(1) + wireLine(2)).utf8)
        feed.append(bytes: Array(bytes[..<20]))
        #expect(!feed.hasPending)
        feed.append(bytes: Array(bytes[20...]))
        let pending = feed.take()
        #expect(pending.entries.map(\.text) == ["Edit Sources/App/Module1.swift: line 1", "Edit Sources/App/Module2.swift: line 2"])
        #expect(!pending.cleared)
        #expect(pending.dropped == 0)
        #expect(feed.take().isEmpty)
    }

    @Test("the feed keeps the newest entries up to its capacity and counts the rest")
    func feedCapacity() {
        let feed = TimelineFeed(capacity: 3)
        feed.append(entries: (0..<5).map { TimelineEntry(kind: "Text", text: "\($0)") })
        feed.append(bytes: Array(wireLine(5, text: "5").utf8))
        let pending = feed.take()
        #expect(pending.entries.map(\.text) == ["3", "4", "5"])
        #expect(pending.dropped == 3)
        #expect(TimelineFeed(capacity: 0).capacity == 1)
    }

    @Test("a reset voids each entry that waits and asks the view to clear")
    func feedReset() {
        let feed = TimelineFeed(capacity: 10)
        feed.append(entries: [TimelineEntry(kind: "Text", text: "old")])
        // A part of a line before the reset must not join a line after it.
        feed.append(bytes: Array("{\"text\":\"half".utf8))
        feed.reset()
        feed.append(bytes: Array(wireLine(1, text: "new").utf8))
        let pending = feed.take()
        #expect(pending.cleared)
        #expect(pending.entries.map(\.text) == ["new"])
        #expect(pending.dropped == 0)
    }

    @Test("the wake handler runs one time between 2 takes")
    func feedWake() {
        let feed = TimelineFeed(capacity: 100)
        let wakes = Mutex(0)
        feed.setWakeHandler { wakes.withLock { $0 += 1 } }
        for index in 0..<10 { feed.append(bytes: Array(wireLine(index).utf8)) }
        #expect(wakes.withLock { $0 } == 1)
        _ = feed.take()
        feed.append(entries: [TimelineEntry(kind: "Text", text: "again")])
        #expect(wakes.withLock { $0 } == 2)
        // A part of a line gives no entry, so it does not wake the view.
        _ = feed.take()
        feed.append(bytes: Array("{\"text\":".utf8))
        #expect(wakes.withLock { $0 } == 2)
    }

    @Test("the feed takes bytes from several threads at the same time")
    func feedThreads() async {
        let feed = TimelineFeed(capacity: 100_000)
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<8 {
                group.addTask {
                    // Each writer sends whole lines, so the lines of 2 writers never mix.
                    for index in 0..<500 { feed.append(bytes: Array(wireLine(writer * 1_000 + index).utf8)) }
                }
            }
        }
        let pending = feed.take()
        #expect(pending.entries.count == 4_000)
        #expect(pending.entries.allSatisfy { $0.kind == "Edit" })
    }

    // MARK: Buffer

    @Test("the buffer holds at most its capacity and says which rows left the top")
    func bufferCap() {
        var buffer = TimelineBuffer(capacity: 8)
        let first = buffer.apply(.init(cleared: false, entries: (0..<5).map { TimelineEntry(kind: "T", text: "\($0)") }, dropped: 0))
        #expect(first == .init(reloadAll: true, removedFromTop: 0, appended: 5))
        let second = buffer.apply(.init(cleared: false, entries: [TimelineEntry(kind: "T", text: "5")], dropped: 0))
        #expect(second == .init(reloadAll: false, removedFromTop: 0, appended: 1))
        let third = buffer.apply(
            .init(cleared: false, entries: (6..<8).map { TimelineEntry(kind: "T", text: "\($0)") }, dropped: 0))
        #expect(third == .init(reloadAll: false, removedFromTop: 0, appended: 2))
        let fourth = buffer.apply(.init(cleared: false, entries: [TimelineEntry(kind: "T", text: "8")], dropped: 0))
        #expect(fourth == .init(reloadAll: false, removedFromTop: 1, appended: 1))
        #expect(buffer.count == 8)
        #expect(buffer.droppedCount == 1)
        #expect(buffer.entry(at: 0)?.text == "1")
        #expect(buffer.entry(at: 7)?.text == "8")
        #expect(buffer.entry(at: 8) == nil)
        #expect(buffer.entry(at: -1) == nil)
    }

    @Test("a batch above the capacity keeps only the newest lines")
    func bufferOverflow() {
        var buffer = TimelineBuffer(capacity: 4)
        _ = buffer.apply(.init(cleared: false, entries: [TimelineEntry(kind: "T", text: "a")], dropped: 0))
        let change = buffer.apply(.init(cleared: false, entries: (0..<10).map { TimelineEntry(kind: "T", text: "\($0)") }, dropped: 6))
        #expect(change.reloadAll)
        #expect(change.appended == 4)
        #expect(change.removedFromTop == 1)
        #expect((0..<buffer.count).compactMap { buffer.entry(at: $0)?.text } == ["6", "7", "8", "9"])
    }

    @Test("a clear loads the table again")
    func bufferClear() {
        var buffer = TimelineBuffer(capacity: 100)
        _ = buffer.apply(.init(cleared: false, entries: (0..<10).map { TimelineEntry(kind: "T", text: "\($0)") }, dropped: 0))
        let change = buffer.apply(.init(cleared: true, entries: [TimelineEntry(kind: "T", text: "new")], dropped: 0))
        #expect(change == .init(reloadAll: true, removedFromTop: 0, appended: 1))
        #expect(buffer.count == 1)
    }

    // MARK: Follow rule

    @Test("the view follows new lines only at the bottom, and counts the lines that the user did not see")
    func follow() {
        var follow = TimelineFollow()
        #expect(follow.isFollowing)
        follow.appended(5)
        #expect(follow.unseen == 0)

        // Within one row of the bottom still counts as the bottom.
        follow.userScrolled(distanceFromBottom: TimelineFollow.threshold)
        #expect(follow.isFollowing)

        follow.userScrolled(distanceFromBottom: TimelineFollow.threshold + 1)
        #expect(!follow.isFollowing)
        follow.appended(3)
        follow.appended(-2)
        #expect(follow.unseen == 3)

        // A scroll back to the bottom follows again.
        follow.userScrolled(distanceFromBottom: 0)
        #expect(follow.isFollowing)
        #expect(follow.unseen == 0)

        follow.userScrolled(distanceFromBottom: 500)
        follow.appended(7)
        follow.resume()
        #expect(follow == TimelineFollow())
        follow.userScrolled(distanceFromBottom: 500)
        follow.reset()
        #expect(follow == TimelineFollow())
    }

    @MainActor
    @Test("the jump button says how many lines are new")
    func jumpTitle() {
        #expect(TimelinePane.jumpTitle(unseen: 0) == "Jump to Latest")
        #expect(TimelinePane.jumpTitle(unseen: 1) == "1 new line - Jump to Latest")
        #expect(TimelinePane.jumpTitle(unseen: 1_204) == "1204 new lines - Jump to Latest")
    }

    // MARK: Controller

    @MainActor
    @Test("the controller moves lines to the table and keeps the follow state")
    func controller() {
        let controller = TimelineController(capacity: 100)
        let table = FakeTable()
        controller.driver = table

        controller.feed.append(entries: (0..<3).map { TimelineEntry(kind: "T", text: "\($0)") })
        controller.flush()
        #expect(controller.lineCount == 3)
        #expect(table.follows == [true])

        controller.userScrolled(distanceFromBottom: 400)
        #expect(!controller.isFollowing)
        controller.feed.append(entries: (3..<5).map { TimelineEntry(kind: "T", text: "\($0)") })
        controller.flush()
        #expect(table.follows == [true, false])
        #expect(controller.unseen == 2)

        controller.resumeFollowing()
        #expect(controller.isFollowing)
        #expect(controller.unseen == 0)
        #expect(table.scrolls == 1)

        // A flush with nothing in the feed does not touch the table.
        controller.flush()
        #expect(table.changes.count == 2)
    }

    @MainActor
    @Test("attach opens one stream, and a new agent closes the stream before")
    func controllerAttach() {
        let controller = TimelineController(capacity: 100)
        let source = RecordingSource()
        let first = AgentKey(machine: "m1", id: "a1")
        let second = AgentKey(machine: "m1", id: "a2")

        controller.attach(to: source, key: first)
        #expect(source.opened == [first])
        #expect(controller.lineCount == 1)
        // The same agent again opens nothing.
        controller.attach(to: source, key: first)
        #expect(source.opened == [first])

        controller.userScrolled(distanceFromBottom: 400)
        controller.attach(to: source, key: second)
        #expect(source.opened == [first, second])
        #expect(source.closed == [TimelineToken(rawValue: 1)])
        // The view of the new agent shows only its lines, and it follows again.
        #expect(controller.lineCount == 1)
        #expect(controller.buffer.entry(at: 0)?.text == "first line of a2")
        #expect(controller.isFollowing)

        controller.detach()
        #expect(source.closed == [TimelineToken(rawValue: 1), TimelineToken(rawValue: 2)])
        #expect(controller.lineCount == 1)
        // With no source the view is empty and opens nothing.
        controller.attach(to: nil, key: first)
        #expect(controller.lineCount == 0)
    }

    // MARK: Burst

    @Test("a burst of 50,000 lines keeps 10,000 lines with a bounded memory")
    func burst() {
        let capacity = TimelineFeed.defaultCapacity
        #expect(capacity == 10_000)
        // A long text in each line, so the bound counts the worst case of the cut.
        let text = String(repeating: "a", count: 2 * TimelineEntry.maxTextLength)

        // Without a frame for the whole burst, the feed holds the capacity and drops the rest.
        let idle = TimelineFeed(capacity: capacity)
        // One line in 50 has the long text, so the buffer holds cut lines. The test stays fast in a debug build.
        for index in 0..<50_000 { idle.append(bytes: Array(wireLine(index, text: index % 50 == 0 ? text : nil).utf8)) }
        let pending = idle.take()
        #expect(pending.entries.count == capacity)
        #expect(pending.dropped == 40_000)
        #expect(pending.entries.last?.tsMs == FleetFixtures.nowMs + 49_999)

        var buffer = TimelineBuffer(capacity: capacity)
        let change = buffer.apply(pending)
        #expect(change.reloadAll)
        #expect(buffer.count == capacity)
        let bound = capacity * TimelineEntry.maxByteCount
        #expect(buffer.byteCount <= bound)
        // 10,000 lines of the longest text stay below 48 MB (the reason of `maxTextLength`).
        #expect(bound < 48 * 1_024 * 1_024)
    }

    @MainActor
    @Test("a burst through the controller ends with the newest 10,000 lines")
    func burstThroughController() {
        let controller = TimelineController()
        let table = FakeTable()
        controller.driver = table
        for chunk in stride(from: 0, to: 50_000, by: 1_000) {
            let bytes = (chunk..<chunk + 1_000).map { wireLine($0) }.joined()
            controller.feed.append(bytes: Array(bytes.utf8))
            controller.flush()
        }
        #expect(controller.lineCount == 10_000)
        #expect(controller.buffer.entry(at: 0)?.tsMs == FleetFixtures.nowMs + 40_000)
        #expect(controller.buffer.entry(at: 9_999)?.tsMs == FleetFixtures.nowMs + 49_999)
        #expect(controller.buffer.droppedCount == 40_000)
        // The table never got a row count above the capacity.
        let rows = table.changes.reduce(0) { rows, change in
            let next = change.reloadAll ? 0 : rows - change.removedFromTop
            return next + change.appended
        }
        #expect(rows == 10_000)
        #expect(table.follows.allSatisfy { $0 })
    }
}

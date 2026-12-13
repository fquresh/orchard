import Foundation
@testable import OrchCore
@testable import OrchardDaemonCore
import Synchronization
import Testing

// Synthetic pi session lines. The shapes follow `PiLineParser`.
private func piPrompt(_ text: String, second: Int) -> String {
    "{\"type\":\"message\",\"timestamp\":\"2026-12-10T10:00:\(String(format: "%02d", second)).000Z\",\"message\":{\"role\":\"user\",\"content\":\(jsonString(text))}}\n"
}

private func piToolCall(id: String, command: String, second: Int) -> String {
    "{\"type\":\"message\",\"timestamp\":\"2026-12-10T10:01:\(String(format: "%02d", second)).000Z\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"toolCall\",\"id\":\"\(id)\",\"name\":\"bash\",\"arguments\":{\"command\":\(jsonString(command))}}]}}\n"
}

private func piToolResult(id: String, second: Int) -> String {
    "{\"type\":\"message\",\"timestamp\":\"2026-12-10T10:01:\(String(format: "%02d", second)).000Z\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"\(id)\",\"isError\":false,\"content\":\"done\"}}\n"
}

/// The events of a snapshot or a write: one JSON object for each line.
private func events(_ text: String) -> [JSONValue] {
    text.split(separator: "\n").compactMap { try? JSONValue.parse(String($0)) }
}

private func events(_ bytes: [UInt8]) -> [JSONValue] {
    events(String(decoding: bytes, as: UTF8.self))
}

private struct Harness {
    let dir = TempDir("streams")
    let gate = TickGate()
    let live = AliveFlag()
    let notes = NoteBox()
    let provider: TimelineStreamProvider
    let output = RecordingOutput()

    init(file: String = "session.jsonl", formats: [TimelineTranscriptFormat] = [.pi], agent: String = "auth-fixes", limits: TimelineStreamProvider.Limits = .init()) {
        let path = dir.sub(file)
        let live = live
        let notes = notes
        let source = TranscriptTimelineSource(formats: formats) { id in id == agent ? TranscriptLocation(path: path) : nil }
        provider = TimelineStreamProvider(
            source: source, isLive: { _ in live.value }, sleep: gate.sleep, limits: limits, log: { notes.add($0) })
    }
}

@Suite("Timeline stream provider")
struct TimelineStreamTests {
    @Test("the backfill is the last 200 events, then live lines follow with the next numbers")
    func backfillAndLive() async throws {
        let h = Harness()
        h.dir.write("session.jsonl", (1...250).map { piPrompt("prompt \($0)", second: $0 % 60) }.joined())
        let result = await h.provider.openStream(openRequest(kind: .timeline), output: h.output)
        #expect(result == .opened(cols: 80, rows: 24, snapshot: .screen))

        await h.provider.snapshot(stream: "s1")
        await waitUntil("the backfill") { await h.output.snapshots.count == 1 }
        let backfill = events(try #require(await h.output.snapshots.first))
        #expect(backfill.count == 200)
        #expect(backfill.first?["seq"]?.intValue == 51)
        #expect(backfill.last?["seq"]?.intValue == 250)
        #expect(backfill.last?["kind"]?.stringValue == "user_prompt")
        #expect(backfill.last?["text"]?.stringValue == "prompt 250")

        h.dir.append("session.jsonl", piToolCall(id: "c1", command: "swift test", second: 1) + piToolResult(id: "c1", second: 2))
        h.gate.tick()
        await waitUntil("two live lines") { await h.output.writes.count == 1 }
        let live = events(try #require(await h.output.writes.first))
        #expect(live.map { $0["seq"]?.intValue } == [251, 252])
        #expect(live.map { $0["kind"]?.stringValue } == ["tool_call", "tool_result"])
        #expect(live.first?["tool"]?.stringValue == "bash")
        #expect(live.first?["arg"]?.stringValue == "swift test")
        #expect(live.last?["tool"]?.stringValue == "bash")
        #expect(live.last?["status"]?.stringValue == "ok")
        // Each write is whole lines.
        #expect(await h.output.writes.allSatisfy { $0.last == 0x0A })

        // A client that fell behind asks again: the same backfill, now with the live events inside.
        await h.provider.snapshot(stream: "s1")
        await waitUntil("a second backfill") { await h.output.snapshots.count == 2 }
        let again = events(try #require(await h.output.snapshots.last))
        #expect(again.count == 200)
        #expect(again.last?["seq"]?.intValue == 252)
        await h.provider.close(stream: "s1")
    }

    @Test("a corrupt line is skipped and counted, and the stream goes on")
    func corruptLine() async throws {
        let h = Harness()
        h.dir.write("session.jsonl", piPrompt("first", second: 1) + "{\"type\":\"message\",\"message\":{\"role\":\"us\n" + piPrompt("second", second: 2))
        _ = await h.provider.openStream(openRequest(kind: .timeline), output: h.output)
        await h.provider.snapshot(stream: "s1")
        await waitUntil("the backfill") { await h.output.snapshots.count == 1 }
        let backfill = events(try #require(await h.output.snapshots.first))
        #expect(backfill.map { $0["text"]?.stringValue } == ["first", "second"])
        #expect(await h.provider.stats.damagedLines == 1)

        // New damage in a live read: binary junk, a half object, and a line that is JSON but no event.
        h.dir.append("session.jsonl", bytes: [0xFF, 0xFE, 0x00, 0x7B, 0x0A])
        h.dir.append("session.jsonl", "{\"type\":\"message\"\n[1,2,3]\n{\"type\":\"unknown\"}\n" + piPrompt("third", second: 3))
        h.gate.tick()
        await waitUntil("the third event") { await h.output.writes.count == 1 }
        #expect(events(try #require(await h.output.writes.first)).map { $0["text"]?.stringValue } == ["third"])
        #expect(await h.provider.stats.damagedLines >= 3)
        #expect(await h.output.ended == nil)
        #expect(h.notes.all.contains { $0.contains("damaged") })
        await h.provider.close(stream: "s1")
    }

    @Test("a transcript that starts again gives a new backfill")
    func restart() async throws {
        let h = Harness()
        h.dir.write("session.jsonl", piPrompt("old one", second: 1) + piPrompt("old two", second: 2) + piPrompt("old three", second: 3))
        _ = await h.provider.openStream(openRequest(kind: .timeline), output: h.output)
        await h.provider.snapshot(stream: "s1")
        await waitUntil("the backfill") { await h.output.snapshots.count == 1 }

        // The file is rewritten in place with fewer bytes: `/clear` or a new session in the same file.
        h.dir.write("session.jsonl", piPrompt("new", second: 9))
        h.gate.tick()
        await waitUntil("the new backfill") { await h.output.snapshots.count == 2 }
        let fresh = events(try #require(await h.output.snapshots.last))
        #expect(fresh.map { $0["text"]?.stringValue } == ["new"])
        #expect(fresh.first?["seq"]?.intValue == 1)
        #expect(await h.output.writes.isEmpty)
        await h.provider.close(stream: "s1")
    }

    @Test("the agent ends: the last lines go out, then the stream ends with closed")
    func agentEnds() async throws {
        let h = Harness()
        h.dir.write("session.jsonl", piPrompt("start", second: 1))
        _ = await h.provider.openStream(openRequest(kind: .timeline), output: h.output)
        h.dir.append("session.jsonl", piPrompt("last words", second: 2))
        h.live.value = false
        h.gate.tick()
        await waitUntil("the end") { await h.output.ended != nil }
        #expect(await h.output.ended == .closed)
        #expect(await h.output.shape.last == "e:closed")
        // The snapshot of the same turn holds the last event. Nothing is lost and nothing comes twice.
        let all = await h.output.calls.compactMap { call -> [JSONValue]? in
            switch call {
            case .write(let bytes), .snapshot(let bytes): return events(bytes)
            default: return nil
            }
        }.flatMap { $0 }
        #expect(all.map { $0["text"]?.stringValue } == ["last words"])
        await waitUntil("the session is gone") { await h.provider.streamCount == 0 }
        await h.provider.close(stream: "s1")
        #expect(await h.output.endCount == 1)
    }

    @Test("the client goes away: no output follows the close")
    func clientGone() async throws {
        let h = Harness()
        h.dir.write("session.jsonl", piPrompt("start", second: 1))
        _ = await h.provider.openStream(openRequest(kind: .timeline), output: h.output)
        await h.provider.close(stream: "s1")
        #expect(await h.provider.streamCount == 0)
        h.dir.append("session.jsonl", piPrompt("later", second: 2))
        h.gate.tick()
        await h.provider.snapshot(stream: "s1")
        await Task.yield()
        #expect(await h.output.calls.isEmpty)
    }

    @Test("open refuses a missing transcript, another kind and a full table")
    func refusals() async {
        var limits = TimelineStreamProvider.Limits()
        limits.maxStreams = 1
        let h = Harness(limits: limits)
        h.dir.write("session.jsonl", piPrompt("x", second: 1))
        #expect(await h.provider.openStream(openRequest(kind: .term), output: h.output) == .refused(.error))
        #expect(await h.provider.openStream(openRequest(stream: "a", kind: .timeline, agent: "nobody"), output: h.output) == .refused(.targetGone))
        let other = Harness()
        // The file does not exist.
        #expect(await other.provider.openStream(openRequest(kind: .timeline), output: other.output) == .refused(.targetGone))
        #expect(await h.provider.openStream(openRequest(stream: "b", kind: .timeline), output: h.output) == .opened(cols: 80, rows: 24, snapshot: .screen))
        #expect(await h.provider.openStream(openRequest(stream: "c", kind: .timeline), output: h.output) == .refused(.limit))
        await h.provider.close(stream: "b")
    }

    @Test("a Claude Code transcript gives the same event kinds")
    func claudeFormat() async throws {
        let h = Harness(formats: [.claudeCode])
        let lines = [
            Line.prompt("fix the login test", at: 1_765_400_000_000),
            Line.toolUse("Bash", id: "t1", input: "{\"command\":\"swift test\"}", at: 1_765_400_001_000, message: "m1"),
            Line.toolResult(id: "t1", at: 1_765_400_002_000, isError: true),
            Line.assistantText("The test failed.", at: 1_765_400_003_000, message: "m2"),
        ]
        h.dir.write("session.jsonl", lines.joined(separator: "\n") + "\n")
        _ = await h.provider.openStream(openRequest(kind: .timeline), output: h.output)
        await h.provider.snapshot(stream: "s1")
        await waitUntil("the backfill") { await h.output.snapshots.count == 1 }
        let backfill = events(try #require(await h.output.snapshots.first))
        #expect(backfill.map { $0["kind"]?.stringValue } == ["user_prompt", "tool_call", "tool_result", "assistant_text"])
        #expect(backfill.map { $0["seq"]?.intValue } == [1, 2, 3, 4])
        #expect(backfill[1]["arg"]?.stringValue == "swift test")
        await h.provider.close(stream: "s1")
    }

    @Test("an adapter snapshot gives new events, and a restart or a gap gives a new backfill")
    func snapshotSource() async {
        let state = Mutex<TimelineSnapshot?>(
            TimelineSnapshot(generation: 1, events: (1...3).map { TimelineEvent(seq: Int64($0), kind: .userPrompt, text: "p\($0)") }, nextSeq: 4))
        let source = SnapshotTimelineSource { _ in state.withLock { $0 } }
        guard let cursor = await source.openCursor(entityID: "a") else { Issue.record("no cursor"); return }
        let first = await cursor.poll()
        #expect(first.restarted && first.events.count == 3)
        #expect(await cursor.poll() == TimelinePoll())

        state.withLock { $0 = TimelineSnapshot(generation: 1, events: (1...5).map { TimelineEvent(seq: Int64($0), kind: .userPrompt, text: "p\($0)") }, nextSeq: 6) }
        let more = await cursor.poll()
        #expect(!more.restarted)
        #expect(more.events.map(\.seq) == [4, 5])

        // The generation changed: the adapter read the transcript again.
        state.withLock { $0 = TimelineSnapshot(generation: 2, events: [TimelineEvent(seq: 1, kind: .userPrompt, text: "n")], nextSeq: 2) }
        let again = await cursor.poll()
        #expect(again.restarted && again.events.map(\.seq) == [1])

        // The adapter dropped events that the cursor did not read.
        state.withLock { $0 = TimelineSnapshot(generation: 2, events: [TimelineEvent(seq: 40, kind: .userPrompt, text: "far")], nextSeq: 41) }
        #expect(await cursor.poll().restarted)

        state.withLock { $0 = nil }
        #expect(await cursor.poll().ended)
        #expect(await SnapshotTimelineSource { _ in nil }.openCursor(entityID: "a") == nil)
    }

    @Test("the composite source takes the first transcript that exists")
    func composite() async {
        let none = SnapshotTimelineSource { _ in nil }
        let some = SnapshotTimelineSource { _ in TimelineSnapshot(generation: 1, events: [], nextSeq: 1) }
        #expect(await CompositeTimelineSource([none, some]).openCursor(entityID: "a") != nil)
        #expect(await CompositeTimelineSource([none, none]).openCursor(entityID: "a") == nil)
    }
}

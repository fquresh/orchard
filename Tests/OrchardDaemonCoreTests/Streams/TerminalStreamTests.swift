import Foundation
@testable import OrchCore
import OrchardDaemonCore
import Synchronization
import Testing

private let pane = PaneKey(session: "", pane: "p1")

private func provider(
    _ source: FakePaneSource, agents: [String: PaneKey] = ["auth-fixes": pane], limits: TerminalStreamProvider.Limits = .init(),
    gate: TickGate = TickGate(), notes: NoteBox = NoteBox()
) -> TerminalStreamProvider {
    TerminalStreamProvider(
        source: source, resolve: { agents[$0] }, limits: limits, sleep: gate.sleep, log: { notes.add($0) })
}

final class NoteBox: Sendable {
    private let box = Mutex<[String]>([])
    func add(_ line: String) { box.withLock { $0.append(line) } }
    var all: [String] { box.withLock { $0 } }
}

@Suite("Terminal stream provider")
struct TerminalStreamTests {
    @Test("open, snapshot first, then the new bytes in order")
    func openSnapshotBytes() async throws {
        let source = FakePaneSource()
        let provider = provider(source)
        let output = RecordingOutput()
        let result = await provider.openStream(openRequest(kind: .term), output: output)
        #expect(result == .opened(cols: 80, rows: 24, snapshot: .screen))

        // The server asks for the first snapshot at once.
        await provider.snapshot(stream: "s1")
        await waitUntil("the first snapshot") { await output.snapshots == ["SNAP@0;"] }

        let feed = source.feed("p1")
        feed.emit(terminalBytes(from: 0, count: 100))
        feed.emit(terminalBytes(from: 100, count: 50))
        await waitUntil("both writes") { await output.writes.count == 2 }
        // A later snapshot shows the state after those bytes, and it comes after them.
        await provider.snapshot(stream: "s1")
        await waitUntil("the second snapshot") { await output.snapshots.count == 2 }
        #expect(await output.shape == ["s7", "w100", "w50", "s9"])
        #expect(await output.snapshots.last == "SNAP@150;")
        #expect(await provider.stats.bytesForwarded == 150)
        await provider.close(stream: "s1")
    }

    @Test("open refuses what it cannot serve")
    func refusals() async {
        let source = FakePaneSource()
        source.setMissing("gone-pane")
        source.setFailing("bad-pane")
        let agents = [
            "auth-fixes": pane, "gone": PaneKey(session: "", pane: "gone-pane"), "bad": PaneKey(session: "", pane: "bad-pane"),
        ]
        let provider = provider(source, agents: agents, limits: { var l = TerminalStreamProvider.Limits(); l.maxStreams = 1; return l }())
        let output = RecordingOutput()
        #expect(await provider.openStream(openRequest(kind: .timeline), output: output) == .refused(.error))
        #expect(await provider.openStream(openRequest(stream: "a", kind: .term, agent: "nobody"), output: output) == .refused(.targetGone))
        #expect(await provider.openStream(openRequest(stream: "b", kind: .term, agent: "gone"), output: output) == .refused(.targetGone))
        #expect(await provider.openStream(openRequest(stream: "c", kind: .term, agent: "bad"), output: output) == .refused(.error))
        let other = ServerHub.StreamOpenRequest(
            stream: "d", kind: .term, target: EntityKey(kind: "repo", id: "x"), cols: 80, rows: 24, mode: .readOnly,
            client: ClientInfo(name: "t", version: "1", instance: "i"), peer: .unix)
        #expect(await provider.openStream(other, output: output) == .refused(.targetGone))
        #expect(await provider.streamCount == 0)
        // One stream fits. The next one hits the limit.
        #expect(await provider.openStream(openRequest(stream: "e", kind: .term), output: output) == .opened(cols: 80, rows: 24, snapshot: .screen))
        #expect(await provider.openStream(openRequest(stream: "f", kind: .term), output: output) == .refused(.limit))
        await provider.close(stream: "e")
    }

    @Test("resize: ignored with a note, or applied and reported")
    func resize() async {
        let source = FakePaneSource()
        let notes = NoteBox()
        let provider = provider(source, notes: notes)
        let output = RecordingOutput()
        _ = await provider.openStream(openRequest(kind: .term), output: output)

        await provider.resize(stream: "s1", cols: 120, rows: 40)
        #expect(source.resizes == [[120, 40]])
        #expect(await provider.stats.resizeIgnored == 1)
        #expect(notes.all.contains { $0.contains("resize ignored") })
        #expect(await output.calls.isEmpty)

        source.setResize(.applied(cols: 100, rows: 30))
        await provider.resize(stream: "s1", cols: 100, rows: 30)
        #expect(await output.shape == ["z100x30"])
        await provider.close(stream: "s1")
    }

    @Test("key input goes to the pane through the source, in order, only for a readWrite stream")
    func input() async {
        let source = FakePaneSource()
        let provider = provider(source)
        let output = RecordingOutput()
        _ = await provider.openStream(openRequest(stream: "rw", kind: .term, mode: .readWrite), output: output)
        _ = await provider.openStream(openRequest(stream: "ro", kind: .term, agent: "auth-fixes", mode: .readOnly), output: output)

        await provider.input(stream: "rw", bytes: Array("yes".utf8))
        await provider.input(stream: "rw", bytes: [0x0D])
        await provider.input(stream: "rw", bytes: [0x1B])
        await provider.input(stream: "ro", bytes: Array("rm -rf".utf8))
        await provider.input(stream: "nobody", bytes: Array("x".utf8))
        #expect(source.sent == [[.text("yes")], [.key("enter")], [.key("esc")]])
        #expect(source.sentPanes == ["p1", "p1", "p1"])
        #expect(await provider.stats.inputDropped == 1)
        await provider.close(stream: "rw")
        await provider.close(stream: "ro")
    }

    @Test("the pane ends: the stream ends with closed, once, and the feed closes")
    func paneEnds() async {
        let source = FakePaneSource()
        let provider = provider(source)
        let output = RecordingOutput()
        _ = await provider.openStream(openRequest(kind: .term), output: output)
        let feed = source.feed("p1")
        feed.emit(terminalBytes(from: 0, count: 10))
        feed.emit(.exited)
        await waitUntil("the stream ended") { await output.ended != nil }
        #expect(await output.shape == ["w10", "e:closed"])
        await waitUntil("the session is gone") { await provider.streamCount == 0 }
        #expect(feed.isClosed)
        // The server closes the stream later. It is a no-op.
        await provider.close(stream: "s1")
        #expect(await output.endCount == 1)
    }

    @Test("a feed that fails ends the stream with error")
    func feedFails() async {
        let source = FakePaneSource()
        let provider = provider(source)
        let output = RecordingOutput()
        _ = await provider.openStream(openRequest(kind: .term), output: output)
        await source.feed("p1").close()
        await waitUntil("the stream ended") { await output.ended != nil }
        #expect(await output.ended == .error)
    }

    @Test("the client goes away: the pump stops, the feed closes and no end is sent")
    func clientGone() async {
        let source = FakePaneSource()
        let provider = provider(source)
        let output = RecordingOutput()
        _ = await provider.openStream(openRequest(kind: .term), output: output)
        let feed = source.feed("p1")
        feed.emit(terminalBytes(from: 0, count: 10))
        await waitUntil("one write") { await output.writes.count == 1 }
        await provider.close(stream: "s1")
        #expect(feed.isClosed)
        #expect(await provider.streamCount == 0)
        feed.emit(terminalBytes(from: 10, count: 10))
        await provider.snapshot(stream: "s1")
        #expect(await output.shape == ["w10"])
    }

    @Test("the agent ends: the stream ends with closed")
    func agentEnds() async {
        let source = FakePaneSource()
        let alive = AliveFlag()
        let gate = TickGate()
        let provider = TerminalStreamProvider(
            source: source, resolve: { _ in alive.value ? pane : nil }, sleep: gate.sleep, log: { _ in })
        let output = RecordingOutput()
        _ = await provider.openStream(openRequest(kind: .term), output: output)
        gate.tick()
        await provider.snapshot(stream: "s1")
        await waitUntil("a snapshot") { await output.snapshots.count == 1 }
        #expect(await output.ended == nil)
        alive.value = false
        gate.tick()
        await waitUntil("the stream ended") { await output.ended != nil }
        #expect(await output.ended == .closed)
        #expect(source.feed("p1").isClosed)
        #expect(await provider.streamCount == 0)
    }

    @Test("a flood of 10 MB: the provider holds one event, never more")
    func floodBounded() async {
        let source = FakePaneSource()
        let provider = provider(source)
        let output = RecordingOutput()
        _ = await provider.openStream(openRequest(kind: .term), output: output)
        let total = 10 * 1_048_576
        source.feed("p1").flood(total)
        await waitUntil("the provider forwarded the flood") { await provider.stats.bytesForwarded == total }
        let stats = await provider.stats
        #expect(stats.largestEvent <= PaneFeedLimits.maxEventBytes)
        #expect(await output.writes.allSatisfy { $0.count <= PaneFeedLimits.maxEventBytes })
        #expect(await output.writes.reduce(0) { $0 + $1.count } == total)
        await provider.close(stream: "s1")
    }
}

final class AliveFlag: @unchecked Sendable {
    private let box = Mutex<Bool>(true)
    var value: Bool {
        get { box.withLock { $0 } }
        set { box.withLock { $0 = newValue } }
    }
}

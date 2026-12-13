import Foundation
@testable import OrchCore
import OrchardDaemonCore
import OrchTransport
import Synchronization
import Testing

/// What one view saw of its stream. It checks each output byte against the fake pane, and it can stall.
private actor ViewLog {
    private(set) var position: UInt64?
    private(set) var bytesSeen = 0
    private(set) var contentFaults = 0
    private(set) var snapshots = 0
    private(set) var info: StreamInfo?
    private(set) var closed: StreamCloseCode?
    private(set) var sizes: [[Int]] = []
    private var inSnapshot = false
    private var snapshot: [UInt8] = []
    /// Bytes that the view took but did not report yet. A stalled view holds them.
    private var unreported = 0
    private(set) var consuming = false

    func note(_ event: StreamEvent) {
        switch event {
        case .output(let bytes):
            bytesSeen += bytes.count
            unreported += bytes.count
            if inSnapshot {
                snapshot.append(contentsOf: bytes)
            } else if let at = position {
                if bytes != terminalBytes(from: at, count: bytes.count) { contentFaults += 1 }
                position = at + UInt64(bytes.count)
            } else {
                contentFaults += 1
            }
        case .opened(let info):
            self.info = info
        case .reset:
            inSnapshot = true
            snapshot = []
        case .snapshotComplete:
            inSnapshot = false
            snapshots += 1
            if let offset = screenOffset(snapshot) { position = offset } else { contentFaults += 1 }
        case .size(let cols, let rows):
            sizes.append([cols, rows])
        case .interrupted:
            inSnapshot = false
        case .closed(let code):
            closed = code
        }
    }

    func setConsuming(_ value: Bool) { consuming = value }

    /// The byte count to report now: everything when the view consumes, else nothing.
    func takeReport() -> Int {
        guard consuming else { return 0 }
        defer { unreported = 0 }
        return unreported
    }
}

private func run(_ stream: ClientStream, log: ViewLog) -> Task<Void, Never> {
    Task {
        for await event in stream.events {
            await log.note(event)
            let report = await log.takeReport()
            if report > 0 { await stream.consumed(report) }
        }
    }
}

/// A stalled client and a flood of 10 MB through the real server, over a unix socket.
///
/// It waits on the real clock with a stated bound (`streamWaitBound`), so `scripts/test.sh` runs it in the real-time pass.
@Suite("Terminal flood over a real socket")
struct TerminalFloodTests {
    @Test("a flood of 10 MB with a stalled client: memory stays bounded and the view ends consistent")
    func flood() async throws {
        let home = ShortHome()
        let pane = PaneKey(session: "", pane: "p1")
        let source = FakePaneSource()
        let provider = TerminalStreamProvider(source: source, resolve: { $0 == "auth-fixes" ? pane : nil })
        let daemon = DaemonInfo(version: "0.1.0", machineID: "machine-1", epoch: "epoch-1", os: "macOS", startedMs: 1_765_400_000_000)
        let server = DaemonServer(
            configuration: ServerHub.Configuration(daemon: daemon),
            handlers: DaemonServer.Handlers(
                authorize: DaemonServer.Handlers.allowAll, command: { _ in .ok }, streams: StreamRouter(term: provider, timeline: nil)))
        let path = home.path + "/d.sock"
        await server.serve(try await NIOListener.bind(.unixSocket(path: path)))
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: path)), client: ClientInfo(name: "test-app", version: "0.1.0", instance: "app-1"))
        await client.start()
        await waitUntil("the link is live") { await client.status.state == .live }

        let stream = await client.openStream(
            StreamRequest(kind: .term, target: EntityKey(kind: "agent", id: "auth-fixes"), cols: 80, rows: 24, mode: .readWrite))
        let view = ViewLog()
        let viewTask = run(stream, log: view)
        await waitUntil("the first snapshot") { await view.snapshots == 1 }
        #expect(await view.info?.snapshot == .screen)
        #expect(await view.position == 0)

        // The view stalls: it takes bytes but reports none. The pane floods 10 MB.
        let total = 10 * 1_048_576
        let feed = source.feed("p1")
        feed.flood(total)
        await waitUntil("the provider read the whole flood") { await provider.stats.bytesForwarded == total }
        let stats = await provider.stats
        #expect(stats.largestEvent <= PaneFeedLimits.maxEventBytes)
        // The server sent no more than the window to a client that reports nothing.
        #expect(await view.bytesSeen <= Limits.standard.window + 64)

        // The view wakes up. It gets a new screen, then the bytes from there to the end, and each byte is right.
        await view.setConsuming(true)
        await stream.consumed(await view.takeReport())
        await waitUntil("the view reached the end of the flood") { await view.position == UInt64(total) }
        #expect(await view.contentFaults == 0)
        #expect(await view.snapshots >= 2)
        // The flood was dropped, not kept: the view saw far less than 10 MB.
        #expect(await view.bytesSeen < total / 2)

        // Input and resize go through the provider to the fake pane.
        #expect(await stream.sendInput(Array("y\r".utf8)))
        await waitUntil("the input arrived") { source.sent == [[.text("y"), .key("enter")]] }
        await stream.resize(cols: 100, rows: 30)
        await waitUntil("the resize was ignored") { await provider.stats.resizeIgnored == 1 }
        #expect(source.resizes == [[100, 30]])

        // The client closes the stream: the provider releases the pane.
        await stream.close()
        await waitUntil("the stream is gone") { await server.streamCount == 0 && feed.isClosed }
        #expect(await provider.streamCount == 0)
        await viewTask.value

        await client.stop()
        await waitUntil("the daemon has no client") { await server.clientCount == 0 }
        await server.shutdown()
    }

    @Test("the pane ends: the client gets closed, and the provider holds nothing")
    func paneEnds() async throws {
        let home = ShortHome()
        let pane = PaneKey(session: "", pane: "p1")
        let source = FakePaneSource()
        let provider = TerminalStreamProvider(source: source, resolve: { _ in pane })
        let daemon = DaemonInfo(version: "0.1.0", machineID: "machine-1", epoch: "epoch-1", os: "macOS", startedMs: 1_765_400_000_000)
        let server = DaemonServer(
            configuration: ServerHub.Configuration(daemon: daemon),
            handlers: DaemonServer.Handlers(
                authorize: DaemonServer.Handlers.allowAll, command: { _ in .ok }, streams: StreamRouter(term: provider, timeline: nil)))
        let path = home.path + "/d.sock"
        await server.serve(try await NIOListener.bind(.unixSocket(path: path)))
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: path)), client: ClientInfo(name: "test-app", version: "0.1.0", instance: "app-1"))
        await client.start()
        await waitUntil("the link is live") { await client.status.state == .live }
        let stream = await client.openStream(
            StreamRequest(kind: .term, target: EntityKey(kind: "agent", id: "auth-fixes"), cols: 80, rows: 24))
        let view = ViewLog()
        await view.setConsuming(true)
        let viewTask = run(stream, log: view)
        await waitUntil("the first snapshot") { await view.snapshots == 1 }
        let feed = source.feed("p1")
        feed.emit(terminalBytes(from: 0, count: 1_000))
        feed.emit(.exited)
        await waitUntil("the client got the end") { await view.closed != nil }
        #expect(await view.closed == .closed)
        #expect(await view.position == 1_000)
        await viewTask.value
        await waitUntil("the stream is gone") { await server.streamCount == 0 && feed.isClosed }
        #expect(await provider.streamCount == 0)
        await client.stop()
        await server.shutdown()
    }
}

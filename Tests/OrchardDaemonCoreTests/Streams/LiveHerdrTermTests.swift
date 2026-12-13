import Foundation
@testable import OrchCore
import OrchardDaemonCore
import OrchTransport
import Synchronization
import Testing

/// The text that the live test types. It is unique, so an old screen line cannot match.
private let marker = "orch-live-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)

/// The pane of the live test, from `ORCH_LIVE_HERDR`, as `<session>/<pane>`. `nil` skips the test.
private let livePane: PaneKey? = {
    guard let value = ProcessInfo.processInfo.environment["ORCH_LIVE_HERDR"], let slash = value.firstIndex(of: "/") else {
        return nil
    }
    let session = String(value[..<slash])
    let pane = String(value[value.index(after: slash)...])
    guard !session.isEmpty, !pane.isEmpty else { return nil }
    return PaneKey(session: session, pane: pane)
}()

/// The screen text that one view saw: the last snapshot and each byte after it.
private actor ScreenLog {
    private(set) var text = ""
    private(set) var snapshots = 0
    private(set) var closed: StreamCloseCode?

    func note(_ event: StreamEvent) {
        switch event {
        case .reset: text = ""
        case .output(let bytes): text += String(decoding: bytes, as: UTF8.self)
        case .snapshotComplete: snapshots += 1
        case .closed(let code): closed = code
        case .opened, .size, .interrupted: break
        }
    }
}

/// A `term` stream on a real herdr pane, through the real `HerdrPaneSource`, server, socket and client.
///
/// The owner makes the pane: a herdr session of its own with one plain shell, never a pane of another project.
/// Run it with `ORCH_LIVE_HERDR=<session>/<pane> ./scripts/test.sh --filter LiveHerdrTermTests`.
/// The daemon finds a pane only through an agent. A plain shell is no agent, so the resolver maps one test id to the pane.
@Suite("Live herdr term stream", .enabled(if: livePane != nil, "set ORCH_LIVE_HERDR=<session>/<pane>"))
struct LiveHerdrTermTests {
    @Test("echo through the stream: the typed command and its output come back on the stream")
    func echo() async throws {
        let pane = try #require(livePane)
        let environment = ProcessInfo.processInfo.environment
        let herdr = try #require(HerdrCLI.locate(environment: environment), "no herdr binary")
        let provider = TerminalStreamProvider(
            source: HerdrPaneSource(executable: herdr, runner: SystemProcessRunner(), environment: environment),
            resolve: { $0 == "live-shell" ? pane : nil })
        let home = ShortHome()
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
            StreamRequest(kind: .term, target: EntityKey(kind: "agent", id: "live-shell"), cols: 100, rows: 30, mode: .readWrite))
        let log = ScreenLog()
        let reader = Task {
            for await event in stream.events {
                await log.note(event)
                if case .output(let bytes) = event { await stream.consumed(bytes.count) }
            }
        }
        await waitUntil("the first screen snapshot") { await log.snapshots >= 1 }

        #expect(await stream.sendInput(Array("echo \(marker)-hi\r".utf8)))
        // The shell echoes the command line, then prints the word: the marker shows 2 times.
        await waitUntil("the command and its output on the stream") {
            await log.text.components(separatedBy: "\(marker)-hi").count >= 3
        }
        #expect(await log.closed == nil)
        let stats = await provider.stats
        print("live-herdr: pane \(pane.session)/\(pane.pane), bytes forwarded \(stats.bytesForwarded), marker seen 2 times")

        await stream.close()
        reader.cancel()
        await client.stop()
        await server.shutdown()
    }
}

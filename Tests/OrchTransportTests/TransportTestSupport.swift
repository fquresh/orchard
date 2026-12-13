import Foundation
import OrchCore
import OrchTransport
import Synchronization
import Testing

/// The environment variable that sets the seed count of each property test, for a soak run: `ORCH_SEEDS=5000`.
let seedCountVariable = "ORCH_SEEDS"

/// The seeds of one property test: `0..<ORCH_SEEDS` when the variable is set, else `0..<fallback`.
/// A value that is not a positive whole number stops the run, so a soak run never runs the defaults by mistake.
func propertySeeds(_ fallback: Int, environment: [String: String] = ProcessInfo.processInfo.environment) -> Range<Int> {
    guard let text = environment[seedCountVariable], !text.isEmpty else { return 0..<fallback }
    guard let count = Int(text), count > 0 else {
        preconditionFailure("\(seedCountVariable) must be a positive whole number, not '\(text)'")
    }
    return 0..<count
}

/// A temporary directory for the files and the sockets of one test. No test uses the real `~/.orchard`.
struct TempDirectory {
    let path: String

    init() throws {
        // A short name: the path of a unix socket has a limit of 103 bytes.
        let name = "orch-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        path = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// The permission bits of a file in the directory, or of each other path.
    static func mode(of path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
    }
}

/// The longest wait of `waitUntil`. A healthy run needs a few ms. The bound is for a machine under load.
let waitBound: Duration = .seconds(20)

/// Waits until the condition holds, and checks it each 2 ms. It records an issue after `waitBound`.
/// A loopback test has no virtual clock, so this bounded wait is the only wait that the transport tests use.
@discardableResult
func waitUntil(
    _ what: String, bound: Duration = waitBound, sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: bound)
    while clock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("no success in \(bound): \(what)", sourceLocation: sourceLocation)
    return false
}

func agentKey(_ id: String) -> EntityKey { EntityKey(kind: "agent", id: id) }

/// A `put` of a small synthetic agent.
func agentPut(_ id: String, _ text: String = "idle") -> Change {
    .put(agentKey(id), data: ["title": .string(id), "activity": .string(text)])
}

/// The byte of a fake terminal at an offset. A view can check each byte from its position alone.
func terminalByte(at offset: UInt64) -> UInt8 {
    UInt8(truncatingIfNeeded: (offset &* 31) &+ (offset >> 8) &+ 7)
}

/// The period of `terminalByte`: both `offset * 31` and `offset >> 8` repeat modulo 256 after 65,536 bytes.
private let terminalPeriod = 65_536

/// Two periods of the pattern, so that one slice gives up to one period from each start.
private let terminalPattern: [UInt8] = (0..<UInt64(2 * terminalPeriod)).map { terminalByte(at: $0) }

/// The bytes of the fake terminal from an offset. A table lookup keeps a flood cheap in a debug build.
func terminalBytes(from offset: UInt64, count: Int) -> [UInt8] {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(count)
    var position = offset
    var left = count
    while left > 0 {
        let start = Int(position % UInt64(terminalPeriod))
        let part = min(left, terminalPeriod)
        bytes.append(contentsOf: terminalPattern[start..<(start + part)])
        position += UInt64(part)
        left -= part
    }
    return bytes
}

/// The snapshot of a fake terminal: its offset as text.
func snapshotBytes(offset: UInt64) -> [UInt8] {
    Array("SNAP@\(offset);".utf8)
}

func snapshotOffset(_ bytes: [UInt8]) -> UInt64? {
    let text = String(decoding: bytes, as: UTF8.self)
    guard text.hasPrefix("SNAP@"), text.hasSuffix(";") else { return nil }
    return UInt64(text.dropFirst(5).dropLast())
}

/// The action names of the tests. The test daemon runs them beside the names of `CommandAction.all`.
let testActions: Set<String> = ["test.fail", "test.ping"]

/// The commands that the test daemon ran.
actor CommandLog {
    private(set) var runs: [String: Int] = [:]
    private(set) var requests: [ServerHub.CommandRequest] = []

    func run(_ request: ServerHub.CommandRequest) -> CommandReply {
        runs[request.id, default: 0] += 1
        requests.append(request)
        switch request.action {
        case "test.fail": return .failed(code: "no_agent")
        default: return .ok
        }
    }

    var total: Int { requests.count }
}

/// Fake terminals as a stream provider. One chain of tasks runs each operation after the one before,
/// so the output and the snapshots of a terminal reach the sink in one order.
actor TestTerminals: StreamProvider {
    struct Terminal {
        var sink: StreamSink
        var total: UInt64 = 0
        var input: [UInt8] = []
        var cols: Int
        var rows: Int
        var snapshots = 0
    }

    private(set) var terminals: [String: Terminal] = [:]
    private(set) var closed: [String] = []
    private var last: Task<Void, Never>?

    private func serial<T: Sendable>(_ operation: @escaping @Sendable (isolated TestTerminals) async -> T) async -> T {
        let previous = last
        let task = Task {
            await previous?.value
            return await operation(self)
        }
        last = Task { _ = await task.value }
        return await task.value
    }

    func open(_ request: ServerHub.StreamOpenRequest, sink: StreamSink) async -> ServerHub.StreamOpenResult {
        await serial { me in
            guard request.target.id != "gone" else { return .refused(.targetGone) }
            me.terminals[request.stream] = Terminal(sink: sink, cols: request.cols, rows: request.rows)
            return .opened(cols: request.cols, rows: request.rows, snapshot: .screen)
        }
    }

    func input(stream: String, bytes: [UInt8]) async {
        await serial { me in me.terminals[stream]?.input.append(contentsOf: bytes) }
    }

    func resize(stream: String, cols: Int, rows: Int) async {
        await serial { me in
            guard let terminal = me.terminals[stream] else { return }
            me.terminals[stream]?.cols = cols
            me.terminals[stream]?.rows = rows
            await terminal.sink.size(cols: cols, rows: rows)
        }
    }

    func snapshot(stream: String) async {
        await serial { me in
            guard let terminal = me.terminals[stream] else { return }
            me.terminals[stream]?.snapshots += 1
            await terminal.sink.snapshot(snapshotBytes(offset: terminal.total))
        }
    }

    func close(stream: String) async {
        await serial { me in
            me.terminals[stream] = nil
            me.closed.append(stream)
        }
    }

    /// The terminal writes `count` more bytes.
    func emit(_ stream: String, count: Int) async {
        await serial { me in
            guard let terminal = me.terminals[stream] else { return }
            me.terminals[stream]?.total += UInt64(count)
            await terminal.sink.write(terminalBytes(from: terminal.total, count: count))
        }
    }

    /// The terminal ends.
    func end(_ stream: String, code: StreamCloseCode) async {
        await serial { me in
            guard let terminal = me.terminals[stream] else { return }
            await terminal.sink.end(code)
        }
    }

    var names: [String] { terminals.keys.sorted() }
}

/// What one view saw of its stream. It checks each output byte against the fake terminal.
actor ViewLog {
    private(set) var events: [StreamEvent] = []
    private(set) var position: UInt64?
    private(set) var bytesSeen = 0
    private(set) var contentFaults = 0
    private(set) var resets = 0
    private(set) var snapshots = 0
    private(set) var info: StreamInfo?
    private(set) var closed: StreamCloseCode?
    private(set) var sizes: [[Int]] = []
    private var inSnapshot = false
    private var snapshot: [UInt8] = []

    func note(_ event: StreamEvent) {
        switch event {
        case .output(let bytes):
            bytesSeen += bytes.count
            if inSnapshot {
                snapshot.append(contentsOf: bytes)
            } else if let at = position {
                if bytes != terminalBytes(from: at, count: bytes.count) { contentFaults += 1 }
                position = at + UInt64(bytes.count)
            } else {
                contentFaults += 1
            }
            // The log keeps the byte count, not the bytes.
            events.append(.output([]))
            return
        case .opened(let info):
            self.info = info
        case .reset:
            resets += 1
            inSnapshot = true
            snapshot = []
        case .snapshotComplete:
            inSnapshot = false
            snapshots += 1
            if let offset = snapshotOffset(snapshot) { position = offset } else { contentFaults += 1 }
        case .size(let cols, let rows):
            sizes.append([cols, rows])
        case .interrupted:
            inSnapshot = false
        case .closed(let code):
            closed = code
        }
        events.append(event)
    }
}

/// Reads the events of a stream into a `ViewLog`, as a view does. It reports each byte that it took.
func runView(_ stream: ClientStream, log: ViewLog, consume: Bool = true) -> Task<Void, Never> {
    Task {
        for await event in stream.events {
            await log.note(event)
            if consume, case .output(let bytes) = event { await stream.consumed(bytes.count) }
        }
    }
}

/// One test daemon: a server with a command log and fake terminals.
struct TestDaemon {
    let server: DaemonServer
    let commands: CommandLog
    let terminals: TestTerminals
    let logs: LogBox

    init(epoch: String = "epoch-1", limits: Limits = .standard, timing: Timing = .standard) {
        let commands = CommandLog()
        let terminals = TestTerminals()
        let logs = LogBox()
        let daemon = DaemonInfo(version: "0.1.0", machineID: "machine-1", epoch: epoch, os: "macOS", startedMs: 1_765_400_000_000)
        let handlers = DaemonServer.Handlers(
            authorize: DaemonServer.Handlers.allowAll, command: { await commands.run($0) }, streams: terminals,
            log: { logs.add($0) })
        self.server = DaemonServer(
            configuration: ServerHub.Configuration(
                daemon: daemon, limits: limits, timing: timing, actions: CommandAction.all.union(testActions)),
            handlers: handlers)
        self.commands = commands
        self.terminals = terminals
        self.logs = logs
    }
}

/// Log lines of a test daemon. A lock guards the list, because the log call is not async.
final class LogBox: Sendable {
    private let lines = Mutex<[String]>([])

    func add(_ line: String) {
        lines.withLock { $0.append(line) }
    }

    var all: [String] { lines.withLock { $0 } }
}

func testClient(_ connector: any LinkConnector, instance: String = "app-1", limits: Limits = .standard, timing: Timing = .standard)
    -> DaemonClient
{
    DaemonClient(
        connector: connector, client: ClientInfo(name: "test-app", version: "0.1.0", instance: instance), limits: limits,
        timing: timing)
}

/// The two real transports of the tests.
enum Transport: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case unixSocket
    case tcp

    var testDescription: String { rawValue }

    /// Binds a listener in the directory, or on `127.0.0.1` with a port that the system selects.
    func listen(in directory: TempDirectory) async throws -> (listener: NIOListener, connector: NIOConnector) {
        switch self {
        case .unixSocket:
            let path = directory.path + "/d.sock"
            let listener = try await NIOListener.bind(.unixSocket(path: path))
            return (listener, NIOConnector(.unixSocket(path: path)))
        case .tcp:
            let listener = try await NIOListener.bind(.tcp(host: "127.0.0.1", port: 0))
            let port = try #require(listener.port)
            return (listener, NIOConnector(.tcp(host: "127.0.0.1", port: port)))
        }
    }
}

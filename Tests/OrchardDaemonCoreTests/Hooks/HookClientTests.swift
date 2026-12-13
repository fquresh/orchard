import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

/// Runs the real `orch-hook` binary against the real hook server on a unix socket in a temporary folder.
/// It never touches `~/.claude` and never starts a model.
@Suite("orch-hook client")
struct HookClientTests {
    /// The binary that `swift test` built next to the test bundle: `<repo>/.build/debug/orch-hook`.
    private static var binary: String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return root.appendingPathComponent(".build/debug/orch-hook").path
    }

    private final class Run: @unchecked Sendable {
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        private let collected = Locked<[UInt8]>([])

        init(arguments: [String], environment: [String: String] = [:]) throws {
            process.executableURL = URL(fileURLWithPath: HookClientTests.binary)
            process.arguments = arguments
            process.environment = environment
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            let collected = self.collected
            stdout.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty { collected.value += Array(data) }
            }
            try process.run()
        }

        func send(_ bytes: [UInt8]) {
            stdin.fileHandleForWriting.write(Data(bytes))
            try? stdin.fileHandleForWriting.close()
        }

        /// Waits for the end of the process, with a bound. Returns the exit code, or `nil` after the bound.
        func exitCode(withinMs: Int64 = 5_000) async -> Int32? {
            let ended = await waitUntil(withinMs: withinMs) { !process.isRunning }
            guard ended else { return nil }
            // The handler may still hold the last bytes.
            _ = await waitUntil(withinMs: 200) { false }
            return process.terminationStatus
        }

        var output: [UInt8] { collected.value }
    }

    @Test("the binary exists, because the test target depends on it")
    func binaryExists() {
        #expect(FileManager.default.isExecutableFile(atPath: Self.binary), "missing \(Self.binary)")
    }

    @Test("with no daemon the client prints nothing and ends with exit code 0")
    func noDaemon() async throws {
        let short = ShortHome()
        let run = try Run(arguments: ["--socket", short.path + "/none.sock"])
        run.send(permissionPayload())
        #expect(await run.exitCode() == 0)
        #expect(run.output.isEmpty)
    }

    @Test("a held request: the client waits, and prints the decision of the app")
    func heldAndApproved() async throws {
        let short = ShortHome()
        let broker = PermissionBroker(clock: FakeClock())
        let server = HookServer(broker: broker)
        let socket = short.path + "/hook.sock"
        try await server.start(socketPath: socket)
        let run = try Run(arguments: ["--hold", "--socket", socket])
        run.send(permissionPayload())
        #expect(await waitUntil { broker.open.count == 1 })
        #expect(run.process.isRunning, "the client must wait for the decision")
        let id = try #require(broker.open.first?.id)
        _ = broker.resolve(id: id, decision: .allow(updatedInput: nil))
        #expect(await run.exitCode() == 0)
        let value = try JSONValue.parse(run.output)
        #expect(value["hookSpecificOutput"]?["decision"]?["behavior"]?.stringValue == "allow")
        await server.stop()
    }

    @Test("a telemetry event: the client prints nothing and the event reaches the daemon")
    func telemetry() async throws {
        let short = ShortHome()
        let events = Locked<[String]>([])
        let server = HookServer(broker: PermissionBroker(clock: FakeClock()), onEvent: { events.value.append($0.name) })
        let socket = short.path + "/hook.sock"
        try await server.start(socketPath: socket)
        let run = try Run(arguments: ["--socket", socket])
        run.send(Array(#"{"session_id":"s1","hook_event_name":"UserPromptSubmit"}"#.utf8))
        #expect(await run.exitCode() == 0)
        #expect(run.output.isEmpty)
        #expect(events.value == ["UserPromptSubmit"])
        await server.stop()
    }

    @Test("the socket path comes from ORCHARD_HOME when no flag is given")
    func homeVariable() async throws {
        let short = ShortHome()
        let events = Locked<[String]>([])
        let server = HookServer(broker: PermissionBroker(clock: FakeClock()), onEvent: { events.value.append($0.name) })
        try await server.start(socketPath: short.path + "/hook.sock")
        let run = try Run(arguments: [], environment: ["ORCHARD_HOME": short.path])
        run.send(Array(#"{"session_id":"s1","hook_event_name":"Stop"}"#.utf8))
        #expect(await run.exitCode() == 0)
        #expect(events.value == ["Stop"])
        await server.stop()
    }

    @Test("when the hook process ends while it waits, the daemon cancels the request")
    func processKilledWhileHeld() async throws {
        let short = ShortHome()
        let broker = PermissionBroker(clock: FakeClock())
        let server = HookServer(broker: broker)
        let socket = short.path + "/hook.sock"
        try await server.start(socketPath: socket)
        let run = try Run(arguments: ["--hold", "--socket", socket])
        run.send(permissionPayload())
        #expect(await waitUntil { broker.open.count == 1 })
        run.process.terminate()
        #expect(await waitUntil { broker.open.isEmpty })
        await server.stop()
    }

    @Test("a payload above 1 MiB is not sent: the client prints nothing and ends with exit code 0")
    func oversizedPayload() async throws {
        let short = ShortHome()
        let broker = PermissionBroker(clock: FakeClock())
        let server = HookServer(broker: broker)
        let socket = short.path + "/hook.sock"
        try await server.start(socketPath: socket)
        let run = try Run(arguments: ["--socket", socket])
        let big = [UInt8](repeating: 0x20, count: HookWire.maxPayload + 10)
        // A thread of its own for the write, which blocks until the client reads. Reason: the global dispatch queue
        // gets no new thread while each core is busy, so in the parallel pass the write waited for seconds and the
        // client did not end within its bound.
        let writer = Thread {
            // The client may end before it reads all bytes. A broken pipe is not a fault of the test.
            signal(SIGPIPE, SIG_IGN)
            run.send(big)
        }
        writer.start()
        #expect(await run.exitCode() == 0)
        #expect(run.output.isEmpty)
        #expect(broker.open.isEmpty)
        await server.stop()
    }
}

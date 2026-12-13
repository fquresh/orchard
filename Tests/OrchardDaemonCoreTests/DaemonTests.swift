import Foundation
import OrchCore
import OrchardDaemonCore
import OrchTransport
import Testing

/// A short temp folder for a daemon home. A unix socket path has at most 103 bytes, and the
/// folder of `NSTemporaryDirectory()` alone uses about half of them.
final class ShortHome: @unchecked Sendable {
    let path: String

    init() {
        var template = Array("/private/tmp/odt-XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress) }
        precondition(made != nil, "mkdtemp failed")
        path = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// The protocol timing for loopback tests: short heartbeats and a short backoff, so a restart shows fast.
func testTiming() -> Timing {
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

/// Waits for the first replica that meets the condition, or returns `nil` after `withinMs`.
/// `reader` lets a caller subscribe before the event, so no update falls between two readers.
func waitForReplica(
    _ client: DaemonClient, reader: ReplicaBatches? = nil, withinMs: Int64,
    _ condition: @escaping @Sendable (ReplicaBatch) -> Bool
) async -> ReplicaBatch? {
    let batches: ReplicaBatches
    if let reader { batches = reader } else { batches = await client.replicaBatches() }
    return await withTaskGroup(of: ReplicaBatch?.self) { group in
        group.addTask {
            for await batch in batches where condition(batch) { return batch }
            return nil
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(withinMs) * 1_000_000)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

private func permissions(_ path: String) -> mode_t? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    return info.st_mode & 0o777
}

private func agentState(_ replica: Replica, _ id: String) -> AgentState? {
    replica.records(AgentRecord.self).first { $0.id == id }?.record.state
}

@Suite("orchard parts")
struct DaemonPartsTests {
    @Test("an absent or empty config gives the defaults, and each key replaces one default")
    func configParse() throws {
        let defaults = DaemonConfig.defaults(userHome: "/home/dev")
        #expect(defaults.claudeHome == "/home/dev/.claude")
        #expect(DaemonConfig.parse(Array("{}".utf8), userHome: "/home/dev") == .success(defaults))
        let text = """
            {"claude_home": "~/other-claude", "claude_agents_command": false, "git_path": "/opt/git/bin/git",
             "log_level": "debug", "log_max_bytes": 131072, "a_later_key": [1, 2]}
            """
        let config = try DaemonConfig.parse(Array(text.utf8), userHome: "/home/dev").get()
        #expect(config.claudeHome == "/home/dev/other-claude")
        #expect(config.claudeAgentsCommand == false)
        #expect(config.gitPath == "/opt/git/bin/git")
        #expect(config.logLevel == .debug)
        #expect(config.logMaxBytes == 131_072)
        #expect(config.claudeBinaries == defaults.claudeBinaries)

        let home = TempDir("orchard-config")
        #expect(DaemonHome(path: home.path).loadConfig(userHome: "/home/dev") == .success(defaults))
    }

    @Test("a config value with a wrong type is an error that names the key", arguments: [
        #"{"claude_agents_command": "yes"}"#, #"{"git_path": "git"}"#, #"{"log_level": "trace"}"#, #"{"log_max_bytes": 10}"#,
        #"{"claude_binaries": ["/a", 3]}"#, "[1]", "not json",
    ])
    func configErrors(_ text: String) {
        guard case .failure(let error) = DaemonConfig.parse(Array(text.utf8), userHome: "/home/dev") else {
            Issue.record("the text must fail: \(text)")
            return
        }
        #expect(!error.description.isEmpty)
        #expect(!error.description.contains("yes") && !error.description.contains("trace"))
    }

    @Test("the flags of orchard")
    func flags() {
        #expect(OrchardCommand.parse([]) == .success(OrchardCommand.Flags()))
        var expected = OrchardCommand.Flags()
        expected.foreground = true
        expected.home = "/tmp/h"
        #expect(OrchardCommand.parse(["--foreground", "--home", "/tmp/h"]) == .success(expected))
        #expect(OrchardCommand.parse(["--home"]) == .failure(ConfigError("--home needs a path")))
        #expect(OrchardCommand.parse(["--bogus"]) == .failure(ConfigError("unknown argument: --bogus")))
    }

    @Test("the home comes from the flag, then ORCHARD_HOME, then ~/.orchard")
    func homeResolve() {
        #expect(DaemonHome.resolve(flag: "/a", environment: ["ORCHARD_HOME": "/b"], userHome: "/home/dev").path == "/a")
        #expect(DaemonHome.resolve(flag: nil, environment: ["ORCHARD_HOME": "/b"], userHome: "/home/dev").path == "/b")
        #expect(DaemonHome.resolve(flag: nil, environment: [:], userHome: "/home/dev").path == "/home/dev/.orchard")
        #expect(DaemonHome.resolve(flag: nil, environment: [:], userHome: "/home/dev").socketPath == "/home/dev/.orchard/orchard.sock")
    }

    @Test("prepare makes the folders with mode 0700, and the machine id stays the same")
    func prepareAndMachineID() throws {
        let dir = TempDir("orchard-home")
        let home = DaemonHome(path: dir.sub("h"))
        try home.prepare()
        #expect(permissions(home.path) == 0o700)
        #expect(permissions(home.logFolder) == 0o700)
        let id = try home.machineID()
        #expect(UUID(uuidString: id) != nil)
        #expect(try home.machineID() == id)
        #expect(permissions(home.machineIDPath) == 0o600)
    }

    @Test("a second lock on one home fails with the pid of the holder, and a release frees it")
    func instanceLock() {
        let dir = TempDir("orchard-lock")
        let path = dir.sub("orchard.lock")
        guard case .acquired(let first) = InstanceLock.acquire(path: path) else {
            Issue.record("the first lock must succeed")
            return
        }
        guard case .held(let pid) = InstanceLock.acquire(path: path) else {
            Issue.record("the second lock must fail")
            return
        }
        #expect(pid == getpid())
        first.release()
        guard case .acquired(let again) = InstanceLock.acquire(path: path) else {
            Issue.record("the lock must be free after the release")
            return
        }
        again.release()
    }

    @Test("the log rotates at its cap, and debug lines need the debug level")
    func logCap() {
        let dir = TempDir("orchard-log")
        let path = dir.sub("orchard.log")
        let log = DaemonLog(path: path, maxBytes: 2_000, level: .info, echo: false, clock: FakeClock())
        log.debug("a debug line")
        for index in 0..<100 { log.info("line \(index) with some words to fill the file") }
        let size = FileIO.status(path)?.size ?? 0
        #expect(size > 0 && size <= 2_000)
        #expect((FileIO.status(path + ".1")?.size ?? 0) > 0)
        guard case .content(let bytes) = FileIO.readFile(path, maxBytes: 4_096) else {
            Issue.record("the log must be readable")
            return
        }
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.contains("line 99"))
        #expect(!text.contains("debug line"))
        #expect(text.hasPrefix("2026-"))
    }
}

/// The end-to-end test of brief H.7. It runs on loopback (a unix socket) with real file watches.
/// Bound: each wait has a stated limit; the whole test ends in well under 10 s.
@Suite("orchard end to end")
struct DaemonEndToEndTests {
    private static let session = "0a1b2c3d-1111-4222-8333-444455556666"
    private static let deltaLimitMs: Int64 = 500

    private func start(home: DaemonHome, fixture: ClaudeFixture, log: DaemonLog) async throws -> DaemonRuntime {
        var config = DaemonConfig.defaults(userHome: "/home/dev")
        config.claudeHome = fixture.home
        config.claudeAgentsCommand = false
        let options = RuntimeOptions(
            home: home, config: config, machine: DaemonEngine.MachineFacts(id: "machine-1", host: "test-host", os: "macOS 26.0.0"),
            childEnvironment: [:], timing: testTiming())
        return try await DaemonRuntime.start(
            options: options, parts: DaemonParts(runner: fixture.runner, processTable: fixture.processes, clock: fixture.clock),
            log: log)
    }

    @Test("a session file change reaches the client in less than 500 ms, and a restart gives a new epoch and a snapshot")
    func endToEnd() async throws {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: Self.session, status: "busy", name: "auth-fixes")
        let short = ShortHome()
        let home = DaemonHome(path: short.path + "/h")
        try home.prepare()
        let log = DaemonLog(path: home.logPath, maxBytes: 1_048_576, level: .debug, echo: false, clock: fixture.clock)
        let agentID = "cc:" + Self.session

        var runtime = try await start(home: home, fixture: fixture, log: log)
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: home.socketPath)),
            client: ClientInfo(name: "orchard-e2e", version: "0", instance: "e2e-1"), timing: testTiming())
        await client.start()

        // 1. The first sync has the machine and the working agent.
        let first = await waitForReplica(client, withinMs: 5_000) { agentState($0.replica, agentID) == .working }
        #expect(first != nil, "no first sync with the agent")
        let machine = first?.replica.records(MachineRecord.self).first
        #expect(machine?.id == "machine-1")
        #expect(machine?.record.host == "test-host")
        #expect(machine?.record.adapters.contains { $0.name == "claude-code" } == true)
        let firstEpoch = await client.status.daemon?.epoch
        #expect(firstEpoch == runtime.epoch)

        // 2. The session file changes. The delta arrives within the limit.
        let started = ContinuousClock.now
        fixture.session(pid: 4242, id: Self.session, status: "waiting", waitingFor: "permission prompt", name: "auth-fixes")
        let delta = await waitForReplica(client, withinMs: 2_000) { agentState($0.replica, agentID) == .needsInput }
        let elapsed = ContinuousClock.now - started
        #expect(delta != nil, "no delta")
        #expect(delta?.updates.contains { $0.cause == .live } == true)
        #expect(elapsed < .milliseconds(Self.deltaLimitMs), "the delta took \(elapsed)")

        // 3. A restart: the client dials again, sees a new epoch and takes a snapshot.
        let reader = await client.replicaBatches()
        await runtime.stop()
        #expect(FileIO.status(home.socketPath) == nil, "stop must remove the socket")
        runtime = try await start(home: home, fixture: fixture, log: log)
        let newEpoch = runtime.epoch
        #expect(newEpoch != firstEpoch)
        let sawSnapshot = Locked(false)
        let after = await waitForReplica(client, reader: reader, withinMs: 5_000) { batch in
            if batch.updates.contains(where: { $0.cause == .snapshot }) { sawSnapshot.value = true }
            return batch.replica.cursor?.epoch == newEpoch && !batch.replica.isSyncing
                && agentState(batch.replica, agentID) == .needsInput
        }
        #expect(after != nil, "no replica of the new epoch after the restart")
        #expect(sawSnapshot.value, "the client took no snapshot")
        #expect(await client.status.daemon?.epoch == newEpoch)

        await client.stop()
        await runtime.stop()
    }

    @Test("a second runtime on a live socket fails with address in use")
    func addressInUse() async throws {
        let fixture = ClaudeFixture()
        let short = ShortHome()
        let home = DaemonHome(path: short.path + "/h")
        try home.prepare()
        let log = DaemonLog(path: home.logPath, maxBytes: 1_048_576, level: .info, echo: false, clock: fixture.clock)
        let runtime = try await start(home: home, fixture: fixture, log: log)
        do {
            let second = try await start(home: home, fixture: fixture, log: log)
            Issue.record("the second bind must fail")
            await second.stop()
        } catch let error as LinkError {
            guard case .addressInUse = error else {
                Issue.record("wrong error: \(error)")
                return
            }
        }
        await runtime.stop()
    }
}

@Suite("orchard stop signals")
struct StopSignalsTests {
    /// The longest wait for the recorded signal. The kernel records it at once; 2 s covers a busy test machine.
    private static let boundMs: Int64 = 2_000

    @Test("a signal right after install is recorded, not lost, and wait returns it")
    func signalRightAfterInstall() async throws {
        // SIGUSR2 stands in for SIGTERM: the default action of SIGTERM would end the test runner.
        let signals = try #require(StopSignals.install([SIGUSR2]))
        defer { signals.restoreDefaults() }
        // The same order as the bug: the signal comes before anyone waits.
        kill(getpid(), SIGUSR2)
        // A race of the wait and a timer. The first one resumes; a lost signal then fails the test, never hangs it.
        let resumed = Locked(false)
        let number: Int32? = await withCheckedContinuation { continuation in
            let finish: @Sendable (Int32?) -> Void = { value in
                let first = resumed.update { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: value) }
            }
            Task { finish(await signals.wait()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(Self.boundMs) * 1_000_000)
                finish(nil)
            }
        }
        #expect(number == SIGUSR2, "the signal was lost")
        // A second wait returns the same first signal at once.
        #expect(await signals.wait() == SIGUSR2)
    }
}

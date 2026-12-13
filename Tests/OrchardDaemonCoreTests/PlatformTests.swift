import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

@Suite("Platform parts")
struct PlatformTests {
    private func request(
        _ executable: String, _ arguments: [String], cwd: String? = nil, env: [String: String] = [:], timeoutMs: Int64 = 10_000,
        maxOutputBytes: Int = 65_536
    ) -> ProcessRequest {
        ProcessRequest(
            executable: executable, arguments: arguments, workingDirectory: cwd, environment: env, timeoutMs: timeoutMs,
            maxOutputBytes: maxOutputBytes)
    }

    // MARK: - The process runner

    @Test("the runner returns the exit code, stdout and stderr")
    func runnerOutput() {
        let runner = SystemProcessRunner()
        let result = runner.run(request("/bin/sh", ["-c", "printf out; printf err >&2; exit 3"]))
        #expect(result == .exited(code: 3, stdout: Array("out".utf8), stderr: Array("err".utf8)))
        #expect(result.successOutput == nil)
        #expect(runner.run(request("/bin/echo", ["api-tests"])).successOutput == Array("api-tests\n".utf8))
    }

    @Test("the runner gives the child the working directory, the given environment only, and no stdin")
    func runnerEnvironment() {
        let dir = TempDir()
        let runner = SystemProcessRunner()
        let result = runner.run(
            request("/bin/sh", ["-c", "pwd; echo \"$ORCH_TEST_VALUE\"; echo \"${HOME:-none}\"; wc -c </dev/stdin"],
                cwd: dir.path, env: ["ORCH_TEST_VALUE": "worker"]))
        let text = String(decoding: result.successOutput ?? [], as: UTF8.self)
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines == [dir.path, "worker", "none", "0"])
    }

    @Test("the runner kills a child that runs too long, with the processes that it started")
    func runnerTimeout() {
        let dir = TempDir()
        let runner = SystemProcessRunner()
        let start = Date()
        // The child starts a grandchild that holds the pipe, and writes both process IDs to a file.
        // Stated bound: the timeout is 300 ms, and the call must return in less than 5 s.
        let script = "sleep 30 & echo $! > pids; echo $$ >> pids; wait"
        let result = runner.run(request("/bin/sh", ["-c", script], cwd: dir.path, timeoutMs: 300))
        #expect(result == .timedOut)
        #expect(Date().timeIntervalSince(start) < 5)
        let pids = (try? String(contentsOfFile: dir.sub("pids"), encoding: .utf8))?.split(separator: "\n").compactMap { Int32($0) } ?? []
        #expect(pids.count == 2)
        let table = SystemProcessTable()
        for pid in pids {
            #expect(table.entry(pid: pid) == nil, "process \(pid) still runs")
        }
    }

    @Test("the runner returns when the child exits, also when a grandchild keeps the pipe open")
    func runnerDoesNotWaitForGrandchild() {
        let dir = TempDir()
        let runner = SystemProcessRunner()
        let start = Date()
        let result = runner.run(request("/bin/sh", ["-c", "sleep 20 & echo $! > pid; echo ready"], cwd: dir.path, timeoutMs: 10_000))
        #expect(result.successOutput == Array("ready\n".utf8))
        #expect(Date().timeIntervalSince(start) < 5)
        // The test stops the process that it started, by its PID.
        if let text = try? String(contentsOfFile: dir.sub("pid"), encoding: .utf8),
            let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            kill(pid, SIGKILL)
        }
    }

    @Test("the runner stops a child that writes too much")
    func runnerOutputLimit() {
        let runner = SystemProcessRunner()
        let result = runner.run(request("/bin/sh", ["-c", "while :; do echo 0123456789abcdef; done"], maxOutputBytes: 4_096))
        #expect(result == .outputTooLarge)
        let small = runner.run(request("/bin/sh", ["-c", "printf 12345"], maxOutputBytes: 5))
        #expect(small.successOutput == Array("12345".utf8))
        #expect(runner.run(request("/bin/sh", ["-c", "printf 123456"], maxOutputBytes: 5)) == .outputTooLarge)
    }

    @Test("the runner reports a program that does not exist, and a signal")
    func runnerFaults() {
        let dir = TempDir()
        let runner = SystemProcessRunner()
        guard case .failedToStart = runner.run(request(dir.sub("no-such-program"), [])) else {
            Issue.record("a missing program must not start")
            return
        }
        guard case .failedToStart = runner.run(request("/bin/echo", ["x"], cwd: dir.sub("no-such-folder"))) else {
            Issue.record("a missing folder must not start")
            return
        }
        #expect(runner.run(request("/bin/sh", ["-c", "kill -TERM $$"])) == .signaled(SIGTERM))
    }

    @Test("the child environment holds the inherited names, a fixed locale and the extra values only")
    func childEnvironment() {
        let base = ["HOME": "/home/dev", "PATH": "/usr/bin", "CLAUDE_SESSION": "x", "HERDR_SOCKET_PATH": "y", "SECRET": "z"]
        let child = ProcessEnvironment.child(base: base, extra: ["GIT_OPTIONAL_LOCKS": "0"])
        #expect(child == ["HOME": "/home/dev", "PATH": "/usr/bin", "LC_ALL": "C", "GIT_OPTIONAL_LOCKS": "0"])
    }

    // MARK: - The process table

    @Test("the process table gives the start time of a live process and nothing for a dead one")
    func processTable() {
        let table = SystemProcessTable()
        let own = table.entry(pid: getpid())
        #expect(own != nil)
        #expect(own?.pid == getpid())
        #expect(own?.parent == getppid())
        let nowMs = SystemClock().wallMs()
        if let own {
            // This process started before now, and less than one day ago.
            #expect(own.startMs <= nowMs)
            #expect(own.startMs > nowMs - 86_400_000)
            #expect(!own.name.isEmpty)
        }
        #expect(table.entry(pid: 0) == nil)
        #expect(table.entry(pid: -1) == nil)

        // A child that ended and that the runner reaped has no entry.
        let dir = TempDir()
        _ = SystemProcessRunner().run(request("/bin/sh", ["-c", "echo $$ > pid"], cwd: dir.path))
        let text = (try? String(contentsOfFile: dir.sub("pid"), encoding: .utf8)) ?? ""
        let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(pid != nil)
        if let pid { #expect(table.entry(pid: pid) == nil) }
    }

    // MARK: - The clock and the files

    @Test("the system clock gives a wall time of today and a monotonic time that does not go back")
    func systemClock() {
        let clock = SystemClock()
        #expect(abs(clock.wallMs() - Int64(Date().timeIntervalSince1970 * 1_000)) < 5_000)
        let a = clock.now()
        let b = clock.now()
        #expect(b >= a)
        #expect(a.milliseconds > 0)
    }

    @Test("a bounded read gives the content, or the reason for no content")
    func fileRead() {
        let dir = TempDir()
        dir.write("a.json", "{\"pid\":1}")
        #expect(FileIO.readFile(dir.sub("a.json"), maxBytes: 100) == .content(Array("{\"pid\":1}".utf8)))
        #expect(FileIO.readFile(dir.sub("a.json"), maxBytes: 9) == .content(Array("{\"pid\":1}".utf8)))
        #expect(FileIO.readFile(dir.sub("a.json"), maxBytes: 8) == .tooLarge(size: 9))
        #expect(FileIO.readFile(dir.sub("none.json"), maxBytes: 100) == .missing)
        dir.makeDir("folder")
        #expect(FileIO.readFile(dir.sub("folder"), maxBytes: 100) == .failed(EINVAL))
        dir.write("empty.json", "")
        #expect(FileIO.readFile(dir.sub("empty.json"), maxBytes: 100) == .content([]))
    }

    @Test("the status of a file changes with its content, and a list of a folder has a limit")
    func fileStatusAndList() {
        let dir = TempDir()
        dir.write("sessions/1.json", "{}")
        let first = FileIO.status(dir.sub("sessions/1.json"))
        #expect(first?.kind == .file)
        #expect(first?.size == 2)
        dir.write("sessions/1.json", "{\"a\":1}")
        let second = FileIO.status(dir.sub("sessions/1.json"))
        #expect(second?.size == 7)
        #expect(second?.inode == first?.inode)
        #expect(FileIO.status(dir.sub("sessions"))?.kind == .directory)
        #expect(FileIO.status(dir.sub("none")) == nil)

        dir.write("sessions/2.json", "{}")
        dir.write("sessions/2.abc.key", "x")
        let all = FileIO.listDirectory(dir.sub("sessions"), limit: 100)
        #expect(all?.names.sorted() == ["1.json", "2.abc.key", "2.json"])
        #expect(all?.truncated == false)
        #expect(FileIO.listDirectory(dir.sub("sessions"), limit: 3)?.truncated == false)
        let cut = FileIO.listDirectory(dir.sub("sessions"), limit: 2)
        #expect(cut?.names.count == 2)
        #expect(cut?.truncated == true)
        #expect(FileIO.listDirectory(dir.sub("none"), limit: 100) == nil)
    }
}

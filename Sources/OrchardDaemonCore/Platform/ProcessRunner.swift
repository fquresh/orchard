#if canImport(Darwin)
import Darwin
#endif

/// One program run that the daemon asks for.
public struct ProcessRequest: Sendable, Equatable {
    /// The absolute path of the program.
    public var executable: String
    /// The arguments, without the program name.
    public var arguments: [String]
    /// The working directory, or `nil` for the directory of the daemon.
    public var workingDirectory: String?
    /// The whole environment of the program. The runner adds nothing.
    public var environment: [String: String]
    /// The longest run time in milliseconds. The runner kills the program after it.
    public var timeoutMs: Int64
    /// The largest byte count that the runner keeps of stdout, and of stderr. The runner kills the program above it.
    public var maxOutputBytes: Int

    /// Creates a request.
    public init(
        executable: String, arguments: [String], workingDirectory: String? = nil, environment: [String: String],
        timeoutMs: Int64, maxOutputBytes: Int
    ) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.timeoutMs = timeoutMs
        self.maxOutputBytes = maxOutputBytes
    }
}

/// The end of one program run. The output of a program is untrusted data.
public enum ProcessResult: Sendable, Equatable {
    /// The program ended by itself with an exit code.
    case exited(code: Int32, stdout: [UInt8], stderr: [UInt8])
    /// A signal ended the program.
    case signaled(Int32)
    /// The program did not end in time. The runner killed it.
    case timedOut
    /// The program wrote more than `maxOutputBytes`. The runner killed it.
    case outputTooLarge
    /// The program did not start. The text says why, with no path.
    case failedToStart(String)
    /// The program started, but the runner could not read its end, for example `waitpid` failed with `ECHILD`.
    /// The result of the program is not known, so a caller must treat it as a failure.
    case unknownExit(String)

    /// The bytes of stdout when the program ended with the exit code 0, else `nil`.
    public var successOutput: [UInt8]? {
        if case .exited(0, let stdout, _) = self { return stdout }
        return nil
    }
}

/// Runs a program and waits for its end. Each adapter and the git poller take one, so a test can replace it.
public protocol ProcessRunner: Sendable {
    /// Runs the program. The call returns after the end of the program or after `timeoutMs`, never later.
    /// It never throws: each fault is a case of the result.
    func run(_ request: ProcessRequest) -> ProcessResult
}

/// The variables that a child program of the daemon gets.
public enum ProcessEnvironment {
    /// The names that pass from the environment of the daemon to a child.
    /// Reason: a child must find its config (`HOME`) and its tools (`PATH`), and it must not get the session
    /// variables of a coding agent that started the daemon by hand (`CLAUDE_*`, `HERDR_*`).
    public static let inheritedNames = ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "SHELL", "XDG_CONFIG_HOME"]

    /// Builds the environment of a child: the inherited names of `base`, then `extra`.
    public static func child(base: [String: String], extra: [String: String] = [:]) -> [String: String] {
        var result: [String: String] = [:]
        for name in inheritedNames {
            if let value = base[name] { result[name] = value }
        }
        // A fixed locale keeps the text of each tool stable for the parsers.
        result["LC_ALL"] = "C"
        for (name, value) in extra { result[name] = value }
        return result
    }
}

#if canImport(Darwin)
/// Runs programs with `posix_spawn`. The call blocks its thread, so the owner calls it from a work queue.
///
/// Guarantees:
/// - The child gets its own process group, no open file of the daemon, and `/dev/null` as stdin.
/// - A child that runs too long or writes too much dies with its whole group.
/// - The runner reads both output pipes at the same time, so a full pipe cannot block the child.
public struct SystemProcessRunner: ProcessRunner {
    /// The longest wait for one `poll` call, in milliseconds.
    /// Reason: the runner must see the exit of a child whose grandchild still holds the pipe.
    static let pollSliceMs: Int64 = 100

    /// Creates the runner.
    public init() {}

    public func run(_ request: ProcessRequest) -> ProcessResult {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0 else { return .failedToStart("pipe: errno \(errno)") }
        guard pipe(&errPipe) == 0 else {
            close(outPipe[0])
            close(outPipe[1])
            return .failedToStart("pipe: errno \(errno)")
        }
        defer {
            close(outPipe[0])
            close(errPipe[0])
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        if let directory = request.workingDirectory {
            posix_spawn_file_actions_addchdir(&actions, directory)
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // CLOEXEC_DEFAULT closes each file of the daemon in the child: the lock file, the sockets, the log.
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGINT, SIGTERM, SIGPIPE, SIGHUP, SIGCHLD] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        let argv = CStringArray([request.executable] + request.arguments)
        let envp = CStringArray(request.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })
        var pid: pid_t = 0
        let spawnError = posix_spawn(&pid, request.executable, &actions, &attributes, argv.pointers, envp.pointers)
        close(outPipe[1])
        close(errPipe[1])
        guard spawnError == 0 else {
            return .failedToStart(String(cString: strerror(spawnError)))
        }

        setNonBlocking(outPipe[0])
        setNonBlocking(errPipe[0])
        let deadline = Self.monotonicMs() + max(0, request.timeoutMs)
        var stdout = PipeReader(fd: outPipe[0], limit: request.maxOutputBytes)
        var stderr = PipeReader(fd: errPipe[0], limit: request.maxOutputBytes)
        var status: Int32 = 0
        var exited = false
        var waitError: Int32?

        while true {
            if !exited {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid { exited = true }
                if waited == -1 && errno != EINTR {
                    // ECHILD: another part of the process reaped the child, or SIGCHLD is ignored.
                    // `status` holds no exit code then, so the result is not known.
                    waitError = errno
                    exited = true
                }
            }
            if exited {
                // The child is gone. Take what the pipes hold now and stop, also when a grandchild holds them open.
                stdout.drain()
                stderr.drain()
                break
            }
            if stdout.overflow || stderr.overflow {
                Self.kill(group: pid, status: &status)
                return .outputTooLarge
            }
            let remaining = deadline - Self.monotonicMs()
            if remaining <= 0 {
                Self.kill(group: pid, status: &status)
                return .timedOut
            }
            var fds: [pollfd] = []
            if !stdout.atEnd { fds.append(pollfd(fd: stdout.fd, events: Int16(POLLIN), revents: 0)) }
            if !stderr.atEnd { fds.append(pollfd(fd: stderr.fd, events: Int16(POLLIN), revents: 0)) }
            let slice = Int32(min(remaining, Self.pollSliceMs))
            if fds.isEmpty {
                // Both pipes are at their end, and the child still runs. Wait for its exit in slices.
                poll(nil, 0, slice)
                continue
            }
            let ready = poll(&fds, nfds_t(fds.count), slice)
            if ready > 0 {
                stdout.drain()
                stderr.drain()
            }
        }
        if let waitError { return .unknownExit("waitpid: errno \(waitError)") }
        if stdout.overflow || stderr.overflow { return .outputTooLarge }
        // The low 7 bits hold the signal number. 0 means a normal exit, and bits 8 to 15 hold the exit code.
        let signal = status & 0x7F
        if signal != 0 { return .signaled(signal) }
        return .exited(code: (status >> 8) & 0xFF, stdout: stdout.bytes, stderr: stderr.bytes)
    }

    private static func kill(group pid: pid_t, status: inout Int32) {
        // The child leads its own group, so the negative ID names the child and each process that it started.
        Darwin.kill(-pid, SIGKILL)
        Darwin.kill(pid, SIGKILL)
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    }

    private static func monotonicMs() -> Int64 {
        Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
    }

    private func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }
}

/// Reads one pipe of a child into a bounded buffer.
private struct PipeReader {
    let fd: Int32
    let limit: Int
    var bytes: [UInt8] = []
    var atEnd = false
    var overflow = false

    init(fd: Int32, limit: Int) {
        self.fd = fd
        self.limit = max(0, limit)
    }

    /// Reads each byte that is ready now. It never blocks.
    mutating func drain() {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while !atEnd && !overflow {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                if bytes.count + count > limit {
                    overflow = true
                } else {
                    bytes.append(contentsOf: chunk[0..<count])
                }
            } else if count == 0 {
                atEnd = true
            } else if errno == EINTR {
                continue
            } else {
                // EAGAIN: no byte is ready. Each other fault ends the pipe.
                if errno != EAGAIN { atEnd = true }
                return
            }
        }
    }
}

/// A `NULL`-terminated array of C strings for `posix_spawn`.
private final class CStringArray {
    let pointers: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    private let count: Int

    init(_ strings: [String]) {
        count = strings.count
        pointers = .allocate(capacity: strings.count + 1)
        for (index, string) in strings.enumerated() {
            pointers[index] = strdup(string)
        }
        pointers[strings.count] = nil
    }

    deinit {
        for index in 0..<count { free(pointers[index]) }
        pointers.deallocate()
    }
}
#endif

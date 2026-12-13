import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

/// A clock that a test moves by hand.
final class FakeClock: DaemonClock, @unchecked Sendable {
    private let lock = NSLock()
    private var wall: Int64
    private var monotonic: Int64

    /// The default wall time is 2026-12-10 12:00:00 UTC.
    init(wallMs: Int64 = 1_796_904_000_000, monotonicMs: Int64 = 1_000_000) {
        wall = wallMs
        monotonic = monotonicMs
    }

    func wallMs() -> Int64 {
        lock.withLock { wall }
    }

    func now() -> Instant {
        lock.withLock { Instant(milliseconds: monotonic) }
    }

    /// Moves both times forward.
    func advance(ms: Int64) {
        lock.withLock {
            wall += ms
            monotonic += ms
        }
    }
}

/// A process table that a test fills by hand.
final class FakeProcessTable: ProcessTable, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Int32: ProcessEntry] = [:]

    func entry(pid: Int32) -> ProcessEntry? {
        lock.withLock { entries[pid] }
    }

    /// Adds a live process.
    func set(pid: Int32, startMs: Int64, name: String = "claude", parent: Int32 = 1) {
        lock.withLock { entries[pid] = ProcessEntry(pid: pid, parent: parent, startMs: startMs, name: name) }
    }

    /// Removes a process: it is dead now.
    func remove(pid: Int32) {
        lock.withLock { entries[pid] = nil }
    }
}

/// A process runner that gives scripted results and records each request.
final class FakeProcessRunner: ProcessRunner, @unchecked Sendable {
    typealias Handler = @Sendable (ProcessRequest) -> ProcessResult?

    private let lock = NSLock()
    private var handlers: [Handler] = []
    private var recorded: [ProcessRequest] = []

    func run(_ request: ProcessRequest) -> ProcessResult {
        let current: [Handler] = lock.withLock {
            recorded.append(request)
            return handlers
        }
        for handler in current.reversed() {
            if let result = handler(request) { return result }
        }
        return .failedToStart("no script for this request")
    }

    /// Adds a handler. The newest handler that returns a result wins.
    func on(_ handler: @escaping Handler) {
        lock.withLock { handlers.append(handler) }
    }

    /// Each request so far.
    var requests: [ProcessRequest] {
        lock.withLock { recorded }
    }
}

extension ProcessResult {
    /// A normal exit with text on stdout.
    static func ok(_ text: String) -> ProcessResult {
        .exited(code: 0, stdout: Array(text.utf8), stderr: [])
    }
}

/// A temporary folder for one test. The folder goes away with the value.
final class TempDir: @unchecked Sendable {
    let path: String

    init(_ label: String = "orchard-test") {
        // `realpath` removes the `/var` to `/private/var` link, so paths compare equal with the output of tools.
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let base = realpath(NSTemporaryDirectory(), &buffer).map { String(cString: $0) } ?? NSTemporaryDirectory()
        path = base + "/" + label + "-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// The absolute path of a relative path below the folder.
    func sub(_ relative: String) -> String {
        path + "/" + relative
    }

    /// Creates a folder below the folder.
    @discardableResult
    func makeDir(_ relative: String) -> String {
        let full = sub(relative)
        try? FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
        return full
    }

    /// Writes a file below the folder and creates its parent folders.
    @discardableResult
    func write(_ relative: String, _ text: String) -> String {
        write(relative, bytes: Array(text.utf8))
    }

    /// Writes bytes to a file below the folder, in place: the inode stays.
    @discardableResult
    func write(_ relative: String, bytes: [UInt8]) -> String {
        let full = sub(relative)
        let parent = (full as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let fd = open(full, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        precondition(fd >= 0, "cannot open a test file")
        defer { close(fd) }
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            precondition(count > 0, "cannot write a test file")
            offset += count
        }
        return full
    }

    /// Appends bytes to a file below the folder.
    func append(_ relative: String, _ text: String) {
        append(relative, bytes: Array(text.utf8))
    }

    /// Appends bytes to a file below the folder.
    func append(_ relative: String, bytes: [UInt8]) {
        let full = sub(relative)
        let fd = open(full, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        precondition(fd >= 0, "cannot open a test file")
        defer { close(fd) }
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            precondition(count > 0, "cannot write a test file")
            offset += count
        }
    }

    /// Removes a file or a folder below the folder.
    func remove(_ relative: String) {
        try? FileManager.default.removeItem(atPath: sub(relative))
    }
}

@Test("the daemon has a name and a version")
func daemonInfo() {
    #expect(OrchardDaemonInfo.name == "orchard")
    #expect(!OrchardDaemonInfo.version.isEmpty)
}

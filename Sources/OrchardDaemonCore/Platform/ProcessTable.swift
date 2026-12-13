#if canImport(Darwin)
import Darwin
#endif

/// One process, as the operating system reports it.
public struct ProcessEntry: Sendable, Equatable {
    /// The process ID.
    public var pid: Int32
    /// The process ID of the parent.
    public var parent: Int32
    /// The start time of the process in milliseconds since the Unix epoch, from the kernel.
    public var startMs: Int64
    /// The short name of the program.
    public var name: String

    /// Creates the value.
    public init(pid: Int32, parent: Int32, startMs: Int64, name: String) {
        self.pid = pid
        self.parent = parent
        self.startMs = startMs
        self.name = name
    }
}

/// A reader of the process table. It is the platform part behind the liveness check of a session.
public protocol ProcessTable: Sendable {
    /// The entry of a live process, or `nil` when no such process exists, when it is a zombie,
    /// or when the daemon must not see it. The call never blocks for long and never fails.
    func entry(pid: Int32) -> ProcessEntry?
}

#if canImport(Darwin)
/// The process table of macOS, read through `libproc`.
///
/// This type exists on macOS only. A Linux daemon needs a reader of `/proc/<pid>/stat` behind the same protocol.
/// No fallback exists on purpose: a reader that finds no process would report each live session as ended.
public struct SystemProcessTable: ProcessTable {
    /// Creates the reader.
    public init() {}

    public func entry(pid: Int32) -> ProcessEntry? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        // A zombie has an entry, but the process is dead.
        guard info.pbi_status != UInt32(SZOMB) else { return nil }
        let name = withUnsafeBytes(of: &info.pbi_name) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return ProcessEntry(
            pid: pid, parent: Int32(clamping: info.pbi_ppid),
            startMs: Int64(clamping: info.pbi_start_tvsec) * 1_000 + Int64(clamping: info.pbi_start_tvusec) / 1_000,
            name: name)
    }
}
#endif

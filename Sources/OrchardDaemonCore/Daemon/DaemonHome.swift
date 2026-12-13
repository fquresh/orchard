import Foundation
import OrchCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The home folder of the daemon: `~/.orchard`, or `ORCHARD_HOME`, or `--home`.
///
/// Layout: `orchard.sock` (the unix socket), `orchard.lock` (one instance), `machine-id`, `config.json` (optional),
/// `log/orchard.log` with one older file `log/orchard.log.1`.
public struct DaemonHome: Sendable, Equatable {
    /// The folder.
    public let path: String

    /// The socket path.
    public var socketPath: String { path + "/orchard.sock" }
    /// The lock file path.
    public var lockPath: String { path + "/orchard.lock" }
    /// The config file path.
    public var configPath: String { path + "/config.json" }
    /// The log folder.
    public var logFolder: String { path + "/log" }
    /// The log file path.
    public var logPath: String { logFolder + "/orchard.log" }
    /// The file of the install UUID: the `id` of the `machine` entity.
    public var machineIDPath: String { path + "/machine-id" }

    /// Creates the value for a path. Nothing is created on disk yet.
    public init(path: String) {
        var clean = path
        while clean.count > 1 && clean.hasSuffix("/") { clean.removeLast() }
        self.path = clean
    }

    /// The home: the flag first, then `ORCHARD_HOME`, then `<user home>/.orchard`.
    public static func resolve(flag: String?, environment: [String: String], userHome: String) -> DaemonHome {
        if let flag, !flag.isEmpty { return DaemonHome(path: flag) }
        if let value = environment["ORCHARD_HOME"], !value.isEmpty { return DaemonHome(path: value) }
        return DaemonHome(path: userHome + "/.orchard")
    }

    /// Creates the folder and the log folder with mode `0700`, and sets the mode of a folder that exists.
    public func prepare() throws(HomeError) {
        for folder in [path, logFolder] {
            if mkdir(folder, 0o700) != 0 && errno != EEXIST { throw HomeError("cannot create the folder \(folder): errno \(errno)") }
            guard FileIO.status(folder)?.kind == .directory else { throw HomeError("\(folder) is not a folder") }
            guard chmod(folder, 0o700) == 0 else { throw HomeError("cannot set mode 0700 on \(folder): errno \(errno)") }
        }
    }

    /// Reads the install UUID, or writes a new one. The `id` of the `machine` entity stays the same over restarts.
    public func machineID() throws(HomeError) -> String {
        if case .content(let bytes) = FileIO.readFile(machineIDPath, maxBytes: 128) {
            let text = TextRules.singleLine(String(decoding: bytes, as: UTF8.self), maxLength: 64)
            if UUID(uuidString: text) != nil { return text.lowercased() }
        }
        let fresh = UUID().uuidString.lowercased()
        let fd = open(machineIDPath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HomeError("cannot write the machine id: errno \(errno)") }
        defer { close(fd) }
        let line = Array((fresh + "\n").utf8)
        guard line.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == line.count else {
            throw HomeError("cannot write the machine id: errno \(errno)")
        }
        return fresh
    }

    /// Reads `config.json` over the defaults. An absent file gives the defaults.
    public func loadConfig(userHome: String) -> Result<DaemonConfig, ConfigError> {
        switch FileIO.readFile(configPath, maxBytes: DaemonConfig.maxFileBytes) {
        case .missing: return .success(.defaults(userHome: userHome))
        case .content(let bytes): return DaemonConfig.parse(bytes, userHome: userHome)
        case .tooLarge: return .failure(ConfigError("config.json is larger than 64 KiB"))
        case .failed(let code): return .failure(ConfigError("cannot read config.json: errno \(code)"))
        }
    }
}

/// A fault of the home folder. The text says what to fix.
public struct HomeError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The reason.
    public var description: String

    /// Creates the error.
    public init(_ description: String) {
        self.description = description
    }
}

/// The lock of one daemon instance for one home. The kernel releases it when the process ends, also after a crash.
public final class InstanceLock: @unchecked Sendable {
    private var fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    /// The result of an attempt to take the lock.
    public enum Attempt {
        /// This process holds the lock now.
        case acquired(InstanceLock)
        /// Another process holds the lock. The value is its pid, when the file names one.
        case held(pid: Int32?)
        /// The lock file cannot be opened.
        case failed(String)
    }

    /// Takes the lock with `flock`, with no wait, and writes the pid into the file.
    public static func acquire(path: String) -> Attempt {
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failed("cannot open the lock file: errno \(errno)") }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            var buffer = [UInt8](repeating: 0, count: 32)
            let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
            close(fd)
            guard code == EWOULDBLOCK else { return .failed("cannot lock the lock file: errno \(code)") }
            let text = count > 0 ? String(decoding: buffer[0..<count], as: UTF8.self) : ""
            return .held(pid: Int32(TextRules.singleLine(text, maxLength: 12)))
        }
        _ = ftruncate(fd, 0)
        let line = Array("\(getpid())\n".utf8)
        _ = line.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        return .acquired(InstanceLock(fd: fd))
    }

    /// Releases the lock. A second call does nothing.
    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit {
        release()
    }
}

/// The log file of the daemon, with a size cap. Each method is safe from each thread.
///
/// Guarantees:
/// - The file never grows above `maxBytes` plus one line: at the cap it moves to `orchard.log.1` and a new file starts.
/// - A write fault never stops the daemon.
/// - `debug` lines reach the file only at the level `debug`.
public final class DaemonLog: @unchecked Sendable {
    private let lock = NSLock()
    private let path: String
    private let maxBytes: Int64
    private let level: DaemonConfig.LogLevel
    private let echo: Bool
    private let clock: any DaemonClock
    private var fd: Int32 = -1
    private var size: Int64 = 0

    /// Opens the log in append mode. `echo` also writes each line to stderr, for `--foreground`.
    public init(path: String, maxBytes: Int64, level: DaemonConfig.LogLevel, echo: Bool, clock: any DaemonClock) {
        self.path = path
        self.maxBytes = maxBytes
        self.level = level
        self.echo = echo
        self.clock = clock
        openFile()
    }

    deinit {
        if fd >= 0 { close(fd) }
    }

    /// Writes a line at the level `info`. The caller puts no session text into it.
    public func info(_ message: String) {
        write("info", message)
    }

    /// Writes a line at the level `debug`.
    public func debug(_ message: @autoclosure () -> String) {
        guard level == .debug else { return }
        write("debug", message())
    }

    /// Writes a line at the level `error`.
    public func error(_ message: String) {
        write("error", message)
    }

    private func openFile() {
        fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        size = FileIO.status(path)?.size ?? 0
    }

    private func write(_ tag: String, _ message: String) {
        let text = Self.timestamp(clock.wallMs()) + " " + tag + " " + TextRules.singleLine(message, maxLength: 1_000) + "\n"
        let bytes = Array(text.utf8)
        lock.withLock {
            if size + Int64(bytes.count) > maxBytes {
                if fd >= 0 { close(fd) }
                _ = rename(path, path + ".1")
                openFile()
            }
            if fd >= 0 {
                let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                if written > 0 { size += Int64(written) }
            }
            if echo { _ = bytes.withUnsafeBytes { Darwin.write(2, $0.baseAddress, $0.count) } }
        }
    }

    /// `2026-12-10T12:00:00.000Z`.
    static func timestamp(_ ms: Int64) -> String {
        let days = ms >= 0 ? ms / 86_400_000 : (ms - 86_399_999) / 86_400_000
        let rest = ms - days * 86_400_000
        // Howard Hinnant, `civil_from_days`.
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        func pad(_ value: Int64, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))T\(pad(rest / 3_600_000, 2)):\(pad(rest / 60_000 % 60, 2)):"
            + "\(pad(rest / 1_000 % 60, 2)).\(pad(rest % 1_000, 3))Z"
    }
}

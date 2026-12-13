import CryptoKit
import Foundation
import OrchCore

#if canImport(Darwin)
import Darwin
#endif

/// One remote decision, as the audit log records it.
public struct AuditRecord: Sendable, Equatable {
    /// The wall time in milliseconds since the Unix epoch.
    public var atMs: Int64
    /// The client: its program name, its instance and how it reached the daemon.
    public var who: Who
    /// The `id` of the `agent` entity, or the `id` of the worktree for a diff.
    public var target: String?
    /// The action name, for example `agent.approve`.
    public var action: String
    /// The ID of the held request that the action answered, or `nil`.
    public var request: String?
    /// The tool name of the request, or `nil`.
    public var tool: String?
    /// The digest of the tool input or of the prompt text. The log never holds the text itself.
    public var inputDigest: String?
    /// The path that the daemon used: `hook`, `herdr` or `signal`. `nil` when no path ran.
    public var path: String?
    /// `ok`, `failed` or `rejected`.
    public var status: String
    /// The machine-readable code of the result, or `nil`.
    public var code: String?

    /// Who sent the command.
    public struct Who: Sendable, Equatable {
        /// The program name of the client.
        public var client: String
        /// The instance of the client.
        public var instance: String
        /// `unix`, or `tailnet:<node id>`.
        public var peer: String

        /// Creates the value.
        public init(client: String, instance: String, peer: String) {
            self.client = client
            self.instance = instance
            self.peer = peer
        }
    }

    /// Creates a record.
    public init(
        atMs: Int64, who: Who, target: String?, action: String, request: String? = nil, tool: String? = nil,
        inputDigest: String? = nil, path: String? = nil, status: String, code: String? = nil
    ) {
        self.atMs = atMs
        self.who = who
        self.target = target
        self.action = action
        self.request = request
        self.tool = tool
        self.inputDigest = inputDigest
        self.path = path
        self.status = status
        self.code = code
    }

    /// The JSON object of the record. It is one line in the file.
    public var json: JSONValue {
        var members: [String: JSONValue] = [
            "ts": .string(DaemonLog.timestamp(atMs)), "ts_ms": .int(atMs),
            "who": [
                "client": .string(who.client), "instance": .string(who.instance), "peer": .string(who.peer),
            ],
            "action": .string(action), "status": .string(status),
        ]
        if let target { members["agent"] = .string(target) }
        if let request { members["request"] = .string(request) }
        if let tool { members["tool"] = .string(tool) }
        if let inputDigest { members["input_digest"] = .string(inputDigest) }
        if let path { members["path"] = .string(path) }
        if let code { members["code"] = .string(code) }
        return .object(members)
    }

    /// The digest of a JSON value: `sha256:` and 64 hex digits of its canonical encoding.
    public static func digest(of value: JSONValue) -> String {
        digest(of: value.encoded())
    }

    /// The digest of a text: `sha256:` and 64 hex digits of its UTF-8 bytes.
    public static func digest(of text: String) -> String {
        digest(of: Array(text.utf8))
    }

    private static func digest(of bytes: [UInt8]) -> String {
        "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

/// The audit log: one JSON line for each remote decision, in `<home>/log/audit.jsonl`.
///
/// Guarantees:
/// - The file has the mode `0600`, also when it existed with another mode.
/// - The file never grows above `maxBytes` plus one line: at the cap it moves to `audit.jsonl.1`, and the older files
///   move up to `audit.jsonl.<keep>`. The oldest file goes away.
/// - A write fault never stops the daemon: `record` returns `false` and the caller logs it.
/// - Each method is safe from each thread.
public final class AuditLog: @unchecked Sendable {
    /// The size at which the file rotates.
    public static let defaultMaxBytes: Int64 = 10 * 1_048_576
    /// The count of old files that the log keeps. Reason: 5 files of 10 MB hold about 100,000 decisions.
    public static let defaultKeep = 4

    private let lock = NSLock()
    private let path: String
    private let maxBytes: Int64
    private let keep: Int
    private var fd: Int32 = -1
    private var size: Int64 = 0

    /// Opens the log in append mode and creates the file with the mode `0600`.
    public init(path: String, maxBytes: Int64 = AuditLog.defaultMaxBytes, keep: Int = AuditLog.defaultKeep) {
        self.path = path
        self.maxBytes = max(1, maxBytes)
        self.keep = max(1, keep)
        openFile()
    }

    deinit {
        if fd >= 0 { close(fd) }
    }

    /// Appends one record as one line. Returns `false` when the write failed.
    @discardableResult
    public func record(_ record: AuditRecord) -> Bool {
        let line = record.json.encoded() + [0x0A]
        return lock.withLock {
            if size + Int64(line.count) > maxBytes, size > 0 { rotate() }
            if fd < 0 { openFile() }
            guard fd >= 0 else { return false }
            let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard written == line.count else { return false }
            size += Int64(written)
            return true
        }
    }

    private func openFile() {
        fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        if fd >= 0 {
            // A file that existed with a wider mode gets 0600 too.
            _ = fchmod(fd, 0o600)
        }
        size = FileIO.status(path)?.size ?? 0
    }

    private func rotate() {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        _ = unlink(path + ".\(keep)")
        var index = keep - 1
        while index >= 1 {
            _ = rename(path + ".\(index)", path + ".\(index + 1)")
            index -= 1
        }
        _ = rename(path, path + ".1")
        openFile()
    }
}

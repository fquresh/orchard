import OrchCore

/// The wire format between `orch-hook` and `orchard` on the hook socket `<home>/hook.sock` (version 1).
///
/// Request: one header line `ORCH-HOOK 1 <length>` and a line feed, then `<length>` bytes: the JSON that Claude Code
/// wrote to the stdin of the hook. Reply: the bytes of the hook answer, then the daemon closes the connection.
/// An empty reply means "no decision": Claude Code then asks the user in the terminal.
/// `Sources/orch-hook/main.swift` holds a copy of the constants below. `HookClientTests` runs the real binary against
/// the real server, so a difference between the two copies fails a test.
public enum HookWire {
    /// The first word of the header line.
    public static let magic = "ORCH-HOOK"
    /// The protocol version of the header line.
    public static let version = 1
    /// The largest payload that the daemon accepts. Reason: a hook payload holds one tool input; 1 MiB is the control limit of the protocol.
    public static let maxPayload = 1_048_576
    /// The longest header line in bytes. Reason: the word, the version and a 7-digit length need 20 bytes.
    public static let maxHeaderBytes = 64
    /// The longest time that a client takes to send its request, in milliseconds. Reason: a local peer writes in microseconds.
    public static let requestTimeoutMs: Int64 = 5_000

    /// The file name of the hook socket in the home folder.
    public static let socketName = "hook.sock"

    /// Builds the header line of a request.
    public static func header(length: Int) -> [UInt8] {
        Array("\(magic) \(version) \(length)\n".utf8)
    }

    /// The parse state of a request that arrives in parts.
    public struct RequestReader: Sendable {
        /// What the reader decided.
        public enum Status: Sendable, Equatable {
            /// The request is not complete.
            case needMore
            /// The request is complete.
            case complete(payload: [UInt8])
            /// The request breaks the format. The text says why, with no peer bytes.
            case invalid(String)
        }

        private var buffer: [UInt8] = []
        private var length: Int?
        private var headerEnd = 0

        /// Creates an empty reader.
        public init() {}

        /// Adds bytes and says where the request stands. Bytes after the payload are an error.
        public mutating func append(_ bytes: [UInt8]) -> Status {
            buffer.append(contentsOf: bytes)
            if length == nil {
                guard let newline = buffer.prefix(HookWire.maxHeaderBytes).firstIndex(of: 0x0A) else {
                    return buffer.count >= HookWire.maxHeaderBytes ? .invalid("the header line is too long") : .needMore
                }
                let line = String(decoding: buffer[..<newline], as: UTF8.self)
                let words = line.split(separator: " ", omittingEmptySubsequences: false)
                guard words.count == 3, words[0] == HookWire.magic, words[1] == String(HookWire.version) else {
                    return .invalid("the header line is not ORCH-HOOK \(HookWire.version)")
                }
                guard let count = Int(words[2]), count >= 0, count <= HookWire.maxPayload, words[2].allSatisfy(\.isNumber) else {
                    return .invalid("the payload length is not valid")
                }
                length = count
                headerEnd = newline + 1
            }
            guard let length else { return .needMore }
            let have = buffer.count - headerEnd
            if have < length { return .needMore }
            if have > length { return .invalid("the request has bytes after its payload") }
            return .complete(payload: Array(buffer[headerEnd...]))
        }
    }
}

extension DaemonHome {
    /// The hook socket path: `<home>/hook.sock`.
    public var hookSocketPath: String { path + "/" + HookWire.socketName }
    /// The audit log path: `<home>/log/audit.jsonl`.
    public var auditPath: String { logFolder + "/audit.jsonl" }
}

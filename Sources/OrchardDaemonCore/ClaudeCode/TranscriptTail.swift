import OrchCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Reads a JSON Lines file that another program appends to, in steps.
///
/// Guarantees:
/// - It keeps a byte offset, and each step reads only the new bytes, in chunks of `chunkBytes`.
///   It never holds a whole file or a whole long line in memory.
/// - A last line with no newline stays unfinished until the rest arrives.
/// - A file that got shorter, a file with another inode, and a file whose bytes before the offset changed
///   all start the read again from byte 0. The owner gets `.restarted` and drops what it derived from the old content.
/// - A line that is not valid JSON is counted and skipped. It never stops the read.
public struct TranscriptTail {
    /// The size of one read. Reason: one read of this size takes far less than 1 ms, and it bounds the memory.
    public static let chunkBytes = 65_536
    /// The count of bytes before the offset that the tail compares at each step, to find a rewrite of the file.
    public static let anchorBytes = 32

    /// What one step found.
    public enum Step: Sendable, Equatable {
        /// No regular file exists at the path.
        case missing
        /// The step read to the end of the file.
        case caughtUp
        /// The step stopped at its byte budget. More bytes wait.
        case moreToRead
    }

    /// Counters since the creation of the tail.
    public struct Stats: Sendable, Equatable {
        /// Lines that parsed.
        public var lines = 0
        /// Lines that were not valid JSON.
        public var damaged = 0
        /// Lines that were too large after the shortening.
        public var dropped = 0
        /// How often the read started again from byte 0.
        public var restarts = 0
        /// The raw byte count of the longest line.
        public var longestLine = 0
    }

    /// The path of the file.
    public let path: String
    /// The byte offset of the next read.
    public private(set) var offset: Int64 = 0
    /// The counters.
    public private(set) var stats = Stats()

    private var inode: UInt64?
    private var anchor: [UInt8] = []
    private var lines = BoundedJSONLines()
    /// `true` while the tail skips the rest of a line that started before the start offset.
    private var syncing = false

    /// Creates a tail at byte 0 of a path. The file does not need to exist yet.
    public init(path: String) {
        self.path = path
    }

    /// Creates a tail that starts at a byte offset, for a file too large to read from the start.
    /// The bytes up to the first newline at or after the offset belong to an earlier line, so the tail skips them.
    /// A restart reads again from byte 0.
    public init(path: String, startingAt start: Int64) {
        self.path = path
        offset = max(0, start)
        syncing = start > 0
    }

    /// Reads at most `maxBytes` new bytes.
    /// - `onRestart` runs before the first line when the read starts again from byte 0.
    /// - `onLine` gets each complete line as a JSON value, in file order.
    public mutating func step(maxBytes: Int, onRestart: () -> Void, onLine: (JSONValue) -> Void) -> Step {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .missing }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .missing }
        let size = Int64(info.st_size)

        var restart = false
        if let known = inode, known != UInt64(info.st_ino) { restart = true }
        if size < offset { restart = true }
        if !restart && !anchor.isEmpty {
            var probe = [UInt8](repeating: 0, count: anchor.count)
            let count = probe.withUnsafeMutableBytes {
                FileIO.preadRetry(fd, $0.baseAddress, $0.count, offset - Int64(anchor.count))
            }
            if count != anchor.count || probe != anchor { restart = true }
        }
        if restart && (offset > 0 || inode != nil) {
            offset = 0
            anchor = []
            syncing = false
            lines.reset()
            stats.restarts += 1
            onRestart()
        }
        inode = UInt64(info.st_ino)

        var budget = max(0, maxBytes)
        var chunk = [UInt8](repeating: 0, count: Self.chunkBytes)
        var reachedEnd = false
        var parsed = 0
        var damaged = 0
        var dropped = 0
        var longest = stats.longestLine
        while budget > 0 {
            let want = min(budget, chunk.count)
            let count = chunk.withUnsafeMutableBytes { FileIO.preadRetry(fd, $0.baseAddress, want, offset) }
            if count <= 0 {
                reachedEnd = true
                break
            }
            var first = 0
            if syncing {
                // Skip to the byte after the first newline. A chunk with no newline is skipped whole.
                if let newline = chunk[0..<count].firstIndex(of: 0x0A) {
                    first = newline + 1
                    syncing = false
                } else {
                    first = count
                }
            }
            chunk.withUnsafeBytes { raw in
                lines.feed(
                    UnsafeRawBufferPointer(rebasing: raw[first..<count]),
                    onLine: { line, rawBytes in
                        longest = max(longest, rawBytes)
                        if let value = try? JSONValue.parse(line, maxDepth: 32) {
                            parsed += 1
                            onLine(value)
                        } else {
                            damaged += 1
                        }
                    },
                    onDropped: { rawBytes in
                        longest = max(longest, rawBytes)
                        dropped += 1
                    })
            }
            let tail = chunk[max(0, count - Self.anchorBytes)..<count]
            anchor = Array((anchor + tail).suffix(Self.anchorBytes))
            offset += Int64(count)
            budget -= count
        }
        stats.lines += parsed
        stats.damaged += damaged
        stats.dropped += dropped
        stats.longestLine = max(longest, lines.pendingRawBytes)
        if reachedEnd { return .caughtUp }
        // The budget ended. The file can have grown since `fstat`, so only a read of 0 bytes proves the end.
        return .moreToRead
    }
}

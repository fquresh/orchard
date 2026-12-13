/// Splits a byte stream into lines for a log view.
///
/// A line ends at `\n`. A `\r` before it is not a part of the line.
/// The bytes can arrive in pieces of any size; a piece can end inside a line or inside a UTF-8 sequence.
/// A line that is longer than `maxLineBytes` is cut there, and its rest up to the next `\n` is dropped.
/// So the memory of the splitter has a bound for each input.
public struct LineSplitter: Sendable {
    /// One line of the stream.
    public struct Line: Sendable, Equatable {
        /// The text of the line, with no line end. Bytes that are not UTF-8 become U+FFFD.
        public var text: String
        /// `true` when the line was longer than the limit and lost its end.
        public var truncated: Bool

        /// Creates a line.
        public init(text: String, truncated: Bool = false) {
            self.text = text
            self.truncated = truncated
        }
    }

    /// The largest byte count of one line. Reason: one stream chunk; a longer line is not readable in a log view.
    public static let defaultMaxLineBytes = 16_384

    /// The largest byte count of one line.
    public let maxLineBytes: Int
    private var partial: [UInt8] = []
    private var skipping = false

    /// Creates a splitter. A limit below 1 becomes 1.
    public init(maxLineBytes: Int = LineSplitter.defaultMaxLineBytes) {
        self.maxLineBytes = max(1, maxLineBytes)
    }

    /// The count of bytes of the line that did not end yet.
    public var pendingByteCount: Int { partial.count }

    /// Adds bytes and returns each line that is complete now.
    public mutating func append(_ bytes: some Sequence<UInt8>) -> [Line] {
        var lines: [Line] = []
        for byte in bytes {
            if byte == 0x0A {
                if skipping {
                    skipping = false
                } else {
                    lines.append(makeLine(truncated: false))
                }
                continue
            }
            if skipping { continue }
            partial.append(byte)
            if partial.count >= maxLineBytes {
                lines.append(makeLine(truncated: true))
                skipping = true
            }
        }
        return lines
    }

    /// Returns the line that did not end yet, when the stream is at its end. Returns `nil` when no byte waits.
    public mutating func flush() -> Line? {
        skipping = false
        guard !partial.isEmpty else { return nil }
        return makeLine(truncated: false)
    }

    private mutating func makeLine(truncated: Bool) -> Line {
        if !truncated, partial.last == 0x0D { partial.removeLast() }
        let line = Line(text: String(decoding: partial, as: UTF8.self), truncated: truncated)
        partial.removeAll(keepingCapacity: true)
        return line
    }
}

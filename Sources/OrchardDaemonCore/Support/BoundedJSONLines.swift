/// Cuts a stream of JSON Lines into lines of a bounded size while the bytes arrive.
///
/// A transcript line of another program can have many megabytes, for example a tool result with a whole file.
/// The daemon needs only the short fields of a line. This type copies a line and shortens each long JSON string
/// in the same pass, so the memory for one line has a fixed limit, and the result is still valid JSON
/// when the input was valid JSON.
///
/// Guarantees:
/// - A newline byte always ends a line. JSON Lines has no raw newline inside a value.
/// - A string keeps its first `maxStringBytes` bytes. The cut never falls inside an escape sequence,
///   inside a UTF-8 sequence, or between the two halves of a surrogate pair.
/// - A shortened line above `softLineBytes` keeps only `tightStringBytes` of each later string.
/// - A shortened line above `maxLineBytes` is dropped whole and counted.
/// - The memory use is `maxLineBytes` plus a small constant, for each input.
public struct BoundedJSONLines {
    /// The bytes that the daemon keeps of one JSON string. Reason: no field that the daemon reads is longer,
    /// and a timeline text is cut to less than this.
    public static let maxStringBytes = 2_048
    /// The bytes that the daemon keeps of one JSON string after the line passed `softLineBytes`.
    public static let tightStringBytes = 64
    /// The size of a shortened line at which the tight string limit starts.
    public static let softLineBytes = 65_536
    /// The largest shortened line. Reason: a line with more than 3,000 strings holds no field that the daemon reads.
    public static let maxLineBytes = 262_144

    private enum Escape {
        case none
        case backslash
        case unicode(remaining: UInt8, value: UInt16)
    }

    private var line: [UInt8] = []
    private var rawBytes = 0
    private var inString = false
    private var skipping = false
    private var stringKept = 0
    private var escape = Escape.none
    private var pendingHighSurrogate = false
    private var dropped = false

    /// Creates the cutter at the start of a line.
    public init() {}

    /// Forgets the unfinished line.
    public mutating func reset() {
        line.removeAll(keepingCapacity: true)
        rawBytes = 0
        inString = false
        skipping = false
        stringKept = 0
        escape = .none
        pendingHighSurrogate = false
        dropped = false
    }

    /// The raw byte count of the unfinished line.
    public var pendingRawBytes: Int { rawBytes }

    /// Takes the next bytes of the stream.
    /// - `onLine` gets each complete shortened line without the newline, and the raw byte count of the line.
    ///   An empty line is not reported.
    /// - `onDropped` gets the raw byte count of each line that was too large after the shortening.
    public mutating func feed(
        _ bytes: UnsafeRawBufferPointer, onLine: (_ line: [UInt8], _ rawBytes: Int) -> Void, onDropped: (_ rawBytes: Int) -> Void
    ) {
        for byte in bytes {
            if byte == 0x0A {
                if dropped {
                    onDropped(rawBytes)
                } else if !line.isEmpty {
                    onLine(line, rawBytes)
                }
                reset()
                continue
            }
            rawBytes += 1
            if dropped { continue }

            var keep = true
            if !inString {
                if byte == 0x22 {
                    inString = true
                    skipping = false
                    stringKept = 0
                    escape = .none
                    pendingHighSurrogate = false
                } else if byte == 0x20 || byte == 0x0D || byte == 0x09 {
                    // White space outside a string carries no data.
                    keep = false
                }
            } else {
                switch escape {
                case .backslash:
                    if byte == 0x75 {
                        escape = .unicode(remaining: 4, value: 0)
                    } else {
                        escape = .none
                        pendingHighSurrogate = false
                    }
                    keep = !skipping
                case .unicode(let remaining, let value):
                    let digit: UInt16
                    switch byte {
                    case 0x30...0x39: digit = UInt16(byte - 0x30)
                    case 0x41...0x46: digit = UInt16(byte - 0x41 + 10)
                    case 0x61...0x66: digit = UInt16(byte - 0x61 + 10)
                    default: digit = 0
                    }
                    let next = value << 4 | digit
                    if remaining <= 1 {
                        escape = .none
                        pendingHighSurrogate = next >= 0xD800 && next <= 0xDBFF
                    } else {
                        escape = .unicode(remaining: remaining - 1, value: next)
                    }
                    keep = !skipping
                case .none:
                    if byte == 0x22 {
                        // The closing quote always stays, so the shortened string is complete.
                        inString = false
                    } else {
                        let limit = line.count > Self.softLineBytes ? Self.tightStringBytes : Self.maxStringBytes
                        if byte == 0x5C {
                            // A cut before an escape is safe, except between the two halves of a surrogate pair.
                            if !skipping && stringKept >= limit && !pendingHighSurrogate { skipping = true }
                            escape = .backslash
                        } else {
                            // A cut is safe before the first byte of a character only.
                            if !skipping && stringKept >= limit && byte & 0xC0 != 0x80 { skipping = true }
                            pendingHighSurrogate = false
                        }
                        keep = !skipping
                    }
                }
                if keep && inString { stringKept += 1 }
            }

            if keep {
                line.append(byte)
                if line.count > Self.maxLineBytes {
                    dropped = true
                    line.removeAll(keepingCapacity: true)
                }
            }
        }
    }
}

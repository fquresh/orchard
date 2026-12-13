/// The type byte of a stream frame.
public enum StreamFrameType: UInt8, Sendable {
    /// Output bytes, daemon to client. `offset` is the offset of the first byte.
    case data = 1
    /// Snapshot bytes, daemon to client. `offset` is the offset at which `data` continues.
    case snapshot = 2
    /// Input bytes, client to daemon. `offset` is the count of input bytes sent before on this `sid`.
    case input = 3
}

/// The flag bits of a stream frame.
public struct StreamFrameFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Clear the view before this frame.
    public static let reset = StreamFrameFlags(rawValue: 1 << 0)
    /// The last frame of a snapshot.
    public static let last = StreamFrameFlags(rawValue: 1 << 1)
    /// Each bit that protocol 1 defines.
    static let known: StreamFrameFlags = [.reset, .last]
}

/// The 16-byte header of a stream frame (big endian).
///
/// ```text
/// byte 0     u8   type      1 DATA, 2 SNAPSHOT, 3 INPUT
/// byte 1     u8   flags     bit 0 RESET, bit 1 LAST
/// byte 2-3   u16  reserved  0
/// byte 4-7   u32  sid
/// byte 8-15  u64  offset
/// ```
public struct StreamFrameHeader: Sendable, Equatable {
    /// The byte count of the header.
    public static let size = 16

    /// The type of the frame.
    public var type: StreamFrameType
    /// The flag bits.
    public var flags: StreamFrameFlags
    /// The stream number that the client picked.
    public var sid: UInt32
    /// The byte offset. Its meaning depends on `type`.
    public var offset: UInt64

    /// Creates a header.
    public init(type: StreamFrameType, flags: StreamFrameFlags = [], sid: UInt32, offset: UInt64) {
        self.type = type
        self.flags = flags
        self.sid = sid
        self.offset = offset
    }

    /// Appends the 16 header bytes to `out`.
    public func write(into out: inout [UInt8]) {
        out.append(type.rawValue)
        out.append(flags.rawValue)
        out.append(0)
        out.append(0)
        for shift in stride(from: 24, through: 0, by: -8) { out.append(UInt8(truncatingIfNeeded: sid >> UInt32(shift))) }
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8(truncatingIfNeeded: offset >> UInt64(shift)))
        }
    }

    /// Decodes a header from the first 16 bytes of `bytes`.
    ///
    /// Returns `nil` for a short buffer, an unknown type, an unknown flag bit or a reserved field that is not 0.
    public init?(_ bytes: some RandomAccessCollection<UInt8>) {
        guard bytes.count >= StreamFrameHeader.size else { return nil }
        let b = Array(bytes.prefix(StreamFrameHeader.size))
        guard let type = StreamFrameType(rawValue: b[0]) else { return nil }
        let flags = StreamFrameFlags(rawValue: b[1])
        guard StreamFrameFlags.known.isSuperset(of: flags), b[2] == 0, b[3] == 0 else { return nil }
        self.type = type
        self.flags = flags
        self.sid = b[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        self.offset = b[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
}

/// One stream frame: a header and its bytes.
public struct StreamFrame: Sendable, Equatable {
    /// The header.
    public var header: StreamFrameHeader
    /// The bytes after the header: 0 to 16,384.
    public var bytes: [UInt8]

    /// Creates a stream frame.
    public init(header: StreamFrameHeader, bytes: [UInt8]) {
        self.header = header
        self.bytes = bytes
    }

    /// The payload of the frame: header, then bytes.
    public func payload() -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(StreamFrameHeader.size + bytes.count)
        header.write(into: &out)
        out.append(contentsOf: bytes)
        return out
    }

    /// The complete frame on the wire, with the 5-byte frame header.
    public func encoded() -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(OrchProtocol.frameHeaderSize + StreamFrameHeader.size + bytes.count)
        Frame.writeHeader(kind: .stream, payloadCount: StreamFrameHeader.size + bytes.count, into: &out)
        header.write(into: &out)
        out.append(contentsOf: bytes)
        return out
    }

    /// Decodes the payload of a frame of kind `stream`. Returns `nil` when the header is not valid.
    public init?(payload: [UInt8]) {
        guard let header = StreamFrameHeader(payload) else { return nil }
        self.header = header
        self.bytes = Array(payload[StreamFrameHeader.size...])
    }
}

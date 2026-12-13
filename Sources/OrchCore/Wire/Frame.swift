/// The kind byte of a frame.
public enum FrameKind: UInt8, Sendable {
    /// One JSON object with a string field `t`.
    case control = 0x01
    /// A 16-byte stream header and up to 16,384 bytes.
    case stream = 0x02
}

/// One frame of the byte stream: a kind and a payload.
public struct Frame: Sendable, Equatable {
    /// The kind of the payload.
    public var kind: FrameKind
    /// The payload bytes.
    public var payload: [UInt8]

    /// Creates a frame.
    public init(kind: FrameKind, payload: [UInt8]) {
        self.kind = kind
        self.payload = payload
    }

    /// The bytes of the frame on the wire: `u32 length` (big endian), `u8 kind`, payload.
    public func encoded() -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(OrchProtocol.frameHeaderSize + payload.count)
        Frame.writeHeader(kind: kind, payloadCount: payload.count, into: &out)
        out.append(contentsOf: payload)
        return out
    }

    /// Appends a frame header to `out`. The payload must be shorter than 2^32 bytes; a longer count is clamped.
    static func writeHeader(kind: FrameKind, payloadCount: Int, into out: inout [UInt8]) {
        let length = UInt32(clamping: payloadCount)
        out.append(UInt8(truncatingIfNeeded: length >> 24))
        out.append(UInt8(truncatingIfNeeded: length >> 16))
        out.append(UInt8(truncatingIfNeeded: length >> 8))
        out.append(UInt8(truncatingIfNeeded: length))
        out.append(kind.rawValue)
    }
}

/// A fault in the byte stream of a peer. Each one ends the connection.
public enum FrameError: Error, Equatable, Sendable {
    /// The first 8 bytes are not the preface. The receiver closes and sends nothing.
    case badPreface
    /// The kind byte is not a known kind.
    case unknownKind(UInt8)
    /// The length field is above the limit for the kind.
    case tooLarge(kind: FrameKind, length: Int, limit: Int)
    /// A stream frame arrived at a time when none is legal.
    case streamNotAllowed
    /// A stream frame is shorter than its 16-byte header.
    case streamTooShort(length: Int)
}

/// An incremental decoder for the preface and the frames of one direction.
///
/// Feed it the bytes in the order of arrival, in pieces of any size.
/// It gives the same frames for each split of the byte stream.
/// It checks the length field before it buffers the payload, so a peer cannot make it hold more than one frame of the legal size.
/// After the first error it stays failed and gives the same error again.
public struct FrameDecoder: Sendable {
    /// The largest control payload that the decoder accepts now. The owner raises it after `welcome`.
    public var maxControlPayload: Int
    /// The largest stream payload (header and bytes) that the decoder accepts now.
    /// The value 0 means that no stream frame is legal, as before `welcome`.
    public var maxStreamPayload: Int

    private var buffer: [UInt8] = []
    private var readIndex = 0
    private var prefaceRemaining: Int
    private var failure: FrameError?

    /// Creates a decoder.
    /// - Parameters:
    ///   - expectPreface: `true` when the byte stream starts with the 8-byte preface.
    ///   - maxControlPayload: the control limit before `welcome`.
    ///   - maxStreamPayload: the stream limit. The default 0 forbids stream frames.
    public init(
        expectPreface: Bool = true, maxControlPayload: Int = Limits.standard.maxControlBeforeWelcome,
        maxStreamPayload: Int = 0
    ) {
        self.prefaceRemaining = expectPreface ? OrchProtocol.preface.count : 0
        self.maxControlPayload = maxControlPayload
        self.maxStreamPayload = maxStreamPayload
    }

    /// `true` when the whole preface arrived and matched, or when the decoder expects none.
    public var prefaceDone: Bool { prefaceRemaining == 0 }

    /// The count of bytes that wait in the decoder.
    public var bufferedByteCount: Int { buffer.count - readIndex }

    /// Adds received bytes.
    public mutating func append(_ bytes: some Sequence<UInt8>) {
        guard failure == nil else { return }
        // Drop the consumed part before the buffer grows.
        if readIndex > 0, readIndex == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readIndex = 0
        } else if readIndex > 65_536 {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
        buffer.append(contentsOf: bytes)
    }

    /// Checks the preface bytes that are present. Returns `true` when the preface is complete.
    ///
    /// It fails at the first wrong byte. It does not wait for all 8 bytes, so a peer that sends "GET " fails at once.
    public mutating func consumePreface() throws(FrameError) -> Bool {
        if let failure { throw failure }
        while prefaceRemaining > 0, readIndex < buffer.count {
            let expected = OrchProtocol.preface[OrchProtocol.preface.count - prefaceRemaining]
            guard buffer[readIndex] == expected else { throw fail(.badPreface) }
            readIndex += 1
            prefaceRemaining -= 1
        }
        return prefaceRemaining == 0
    }

    /// Returns the next complete frame, or `nil` when more bytes are necessary.
    ///
    /// The owner calls it again after each frame, because a frame can change the limits (`welcome`).
    public mutating func next() throws(FrameError) -> Frame? {
        guard try consumePreface() else { return nil }
        let available = buffer.count - readIndex
        guard available >= OrchProtocol.frameHeaderSize else { return nil }
        let length =
            Int(buffer[readIndex]) << 24 | Int(buffer[readIndex + 1]) << 16 | Int(buffer[readIndex + 2]) << 8
            | Int(buffer[readIndex + 3])
        let kindByte = buffer[readIndex + 4]
        guard let kind = FrameKind(rawValue: kindByte) else { throw fail(.unknownKind(kindByte)) }
        switch kind {
        case .control:
            guard length <= maxControlPayload else {
                throw fail(.tooLarge(kind: kind, length: length, limit: maxControlPayload))
            }
        case .stream:
            guard maxStreamPayload > 0 else { throw fail(.streamNotAllowed) }
            guard length <= maxStreamPayload else {
                throw fail(.tooLarge(kind: kind, length: length, limit: maxStreamPayload))
            }
            guard length >= StreamFrameHeader.size else { throw fail(.streamTooShort(length: length)) }
        }
        guard available >= OrchProtocol.frameHeaderSize + length else { return nil }
        let start = readIndex + OrchProtocol.frameHeaderSize
        let payload = Array(buffer[start..<(start + length)])
        readIndex = start + length
        return Frame(kind: kind, payload: payload)
    }

    private mutating func fail(_ error: FrameError) -> FrameError {
        failure = error
        buffer = []
        readIndex = 0
        return error
    }
}

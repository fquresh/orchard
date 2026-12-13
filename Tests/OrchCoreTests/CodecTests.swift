import OrchCore
import Testing

@Suite("Frame codec")
struct CodecTests {
    /// A byte stream with the preface, two control frames and one stream frame.
    static func sampleStream() -> (bytes: [UInt8], frames: [Frame]) {
        let ping = ControlMessage.ping(n: 7)
        let pong = ControlMessage.pong(n: 7, head: 42)
        let data = StreamFrame(
            header: StreamFrameHeader(type: .data, sid: 3, offset: 918_273), bytes: Array("hello\r\n".utf8))
        let frames = [
            Frame(kind: .control, payload: ping.payload()), Frame(kind: .control, payload: pong.payload()),
            Frame(kind: .stream, payload: data.payload()),
        ]
        return (OrchProtocol.preface + frames.flatMap { $0.encoded() }, frames)
    }

    static func decodeAll(_ pieces: [[UInt8]]) throws -> [Frame] {
        var decoder = FrameDecoder(maxStreamPayload: StreamFrameHeader.size + 16_384)
        var frames: [Frame] = []
        for piece in pieces {
            decoder.append(piece)
            while let frame = try decoder.next() { frames.append(frame) }
        }
        #expect(decoder.bufferedByteCount == 0)
        return frames
    }

    @Test("a frame survives a round trip")
    func roundTrip() throws {
        let sample = Self.sampleStream()
        #expect(try Self.decodeAll([sample.bytes]) == sample.frames)
        #expect(hex(Frame(kind: .control, payload: [0x7B, 0x7D]).encoded()) == "00000002017b7d")
    }

    @Test("the decoder gives the same frames for a split at each boundary")
    func splitAtEachBoundary() throws {
        let sample = Self.sampleStream()
        for cut in 0...sample.bytes.count {
            let pieces = [Array(sample.bytes[..<cut]), Array(sample.bytes[cut...])]
            #expect(try Self.decodeAll(pieces) == sample.frames, "cut at \(cut)")
        }
        // One byte at a time.
        #expect(try Self.decodeAll(sample.bytes.map { [$0] }) == sample.frames)
    }

    @Test("the decoder gives the same frames for random splits")
    func randomSplits() async {
        await forEachSeed(propertySeeds(100)) { seed in try self.randomSplits(seed: seed) }
    }

    /// One seed of `randomSplits`.
    private func randomSplits(seed: Int) throws {
        var random = SeededRandom(seed: UInt64(seed))
        let sample = Self.sampleStream()
        let pieces = randomPieces(sample.bytes, maxPiece: 9, random: &random)
        #expect(try Self.decodeAll(pieces) == sample.frames, "seed \(seed)")
    }

    @Test("an HTTP request line fails at its first byte")
    func httpRequestLine() {
        var decoder = FrameDecoder()
        decoder.append(Array("G".utf8))
        #expect(throws: FrameError.badPreface) { try decoder.next() }
        // The decoder stays failed.
        decoder.append(OrchProtocol.preface)
        #expect(throws: FrameError.badPreface) { try decoder.next() }
        #expect(!decoder.prefaceDone)
    }

    @Test("a wrong byte at each preface position fails", arguments: 0..<8)
    func wrongPrefaceByte(position: Int) {
        var preface = OrchProtocol.preface
        preface[position] ^= 0x01
        var decoder = FrameDecoder()
        decoder.append(preface)
        #expect(throws: FrameError.badPreface) { try decoder.next() }
    }

    @Test("a part of the preface is not an error")
    func partialPreface() throws {
        var decoder = FrameDecoder()
        decoder.append(OrchProtocol.preface.prefix(5))
        #expect(try decoder.next() == nil)
        #expect(!decoder.prefaceDone)
        decoder.append(OrchProtocol.preface.suffix(3))
        #expect(try decoder.consumePreface())
        #expect(decoder.prefaceDone)
    }

    @Test("an unknown frame kind fails")
    func unknownKind() {
        var decoder = FrameDecoder(expectPreface: false)
        decoder.append([0, 0, 0, 1, 0x03, 0x00])
        #expect(throws: FrameError.unknownKind(0x03)) { try decoder.next() }
    }

    @Test("the control limit is exact, before the payload arrives")
    func controlLimit() throws {
        var atLimit = FrameDecoder(expectPreface: false, maxControlPayload: 16_384)
        atLimit.append([0x00, 0x00, 0x40, 0x00, 0x01])
        #expect(try atLimit.next() == nil)
        atLimit.append([UInt8](repeating: 0x20, count: 16_384))
        #expect(try atLimit.next()?.payload.count == 16_384)

        var above = FrameDecoder(expectPreface: false, maxControlPayload: 16_384)
        above.append([0x00, 0x00, 0x40, 0x01, 0x01])
        #expect(throws: FrameError.tooLarge(kind: .control, length: 16_385, limit: 16_384)) { try above.next() }

        var afterWelcome = FrameDecoder(expectPreface: false, maxControlPayload: 16_384)
        afterWelcome.maxControlPayload = 1_048_576
        afterWelcome.append([0x00, 0x10, 0x00, 0x00, 0x01])
        #expect(try afterWelcome.next() == nil)
        var aboveLarge = FrameDecoder(expectPreface: false, maxControlPayload: 1_048_576)
        aboveLarge.append([0x00, 0x10, 0x00, 0x01, 0x01])
        #expect(throws: FrameError.tooLarge(kind: .control, length: 1_048_577, limit: 1_048_576)) {
            try aboveLarge.next()
        }
        var huge = FrameDecoder(expectPreface: false, maxControlPayload: 1_048_576)
        huge.append([0xFF, 0xFF, 0xFF, 0xFF, 0x01])
        #expect(throws: FrameError.self) { try huge.next() }
    }

    @Test("the stream limits are exact")
    func streamLimits() throws {
        var before = FrameDecoder(expectPreface: false)
        before.append([0x00, 0x00, 0x00, 0x10, 0x02])
        #expect(throws: FrameError.streamNotAllowed) { try before.next() }

        var short = FrameDecoder(expectPreface: false, maxStreamPayload: 16 + 16_384)
        short.append([0x00, 0x00, 0x00, 0x0F, 0x02])
        #expect(throws: FrameError.streamTooShort(length: 15)) { try short.next() }

        var above = FrameDecoder(expectPreface: false, maxStreamPayload: 16 + 16_384)
        above.append([0x00, 0x00, 0x40, 0x11, 0x02])
        #expect(throws: FrameError.tooLarge(kind: .stream, length: 16_401, limit: 16_400)) { try above.next() }

        var atLimit = FrameDecoder(expectPreface: false, maxStreamPayload: 16 + 16_384)
        let frame = StreamFrame(
            header: StreamFrameHeader(type: .snapshot, flags: [.reset, .last], sid: 1, offset: 5),
            bytes: [UInt8](repeating: 0x41, count: 16_384))
        atLimit.append(frame.encoded())
        let decoded = try #require(try atLimit.next())
        #expect(StreamFrame(payload: decoded.payload) == frame)
    }

    @Test("an empty payload is a legal frame")
    func emptyPayload() throws {
        var decoder = FrameDecoder(expectPreface: false)
        decoder.append([0, 0, 0, 0, 0x01])
        #expect(try decoder.next() == Frame(kind: .control, payload: []))
    }

    @Test("the stream header has the bytes of the specification")
    func streamHeaderBytes() throws {
        let header = StreamFrameHeader(type: .data, flags: [.reset], sid: 0x0102_0304, offset: 0x0A0B_0C0D_0E0F_1011)
        var out: [UInt8] = []
        header.write(into: &out)
        #expect(hex(out) == "01010000010203040a0b0c0d0e0f1011")
        #expect(StreamFrameHeader(out) == header)
        for type in [StreamFrameType.data, .snapshot, .input] {
            let h = StreamFrameHeader(type: type, flags: [.last], sid: 9, offset: UInt64.max)
            var bytes: [UInt8] = []
            h.write(into: &bytes)
            #expect(bytes.count == StreamFrameHeader.size)
            #expect(StreamFrameHeader(bytes) == h)
        }
    }

    @Test("a bad stream header gives nil")
    func badStreamHeader() throws {
        let good = try #require(bytes(hex: "01000000000000030000000000000000"))
        #expect(StreamFrameHeader(good) != nil)
        #expect(StreamFrameHeader(good.dropLast()) == nil)
        var unknownType = good
        unknownType[0] = 9
        #expect(StreamFrameHeader(unknownType) == nil)
        var zeroType = good
        zeroType[0] = 0
        #expect(StreamFrameHeader(zeroType) == nil)
        var reserved = good
        reserved[3] = 1
        #expect(StreamFrameHeader(reserved) == nil)
        var unknownFlag = good
        unknownFlag[1] = 0x04
        #expect(StreamFrameHeader(unknownFlag) == nil)
        #expect(StreamFrame(payload: Array(good.dropLast())) == nil)
    }
}

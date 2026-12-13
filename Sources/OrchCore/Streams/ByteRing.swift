/// The newest bytes of one output stream, with the absolute offset of each byte.
///
/// The daemon always reads the output of a terminal and never slows the agent.
/// This ring holds the newest `capacity` bytes. Older bytes are gone.
/// The offset counts each byte that the stream ever made, so a client can resume by offset.
public struct ByteRing: Sendable {
    /// The largest count of bytes that the ring holds. At least 1.
    public let capacity: Int
    /// The offset after the newest byte: the count of bytes that the stream made.
    public private(set) var endOffset: UInt64
    private var storage: [UInt8] = []
    /// The position of the oldest byte in `storage`, when the ring is full.
    private var head = 0

    /// Creates an empty ring. A capacity below 1 becomes 1.
    /// - Parameter startOffset: the offset of the first byte that the ring will get.
    public init(capacity: Int, startOffset: UInt64 = 0) {
        self.capacity = max(1, capacity)
        self.endOffset = startOffset
    }

    /// The count of bytes that the ring holds.
    public var count: Int { storage.count }

    /// The offset of the oldest byte that the ring holds.
    public var startOffset: UInt64 { endOffset - UInt64(storage.count) }

    /// `true` when a reader at `offset` lost no byte: the offset is in the ring or at its end.
    public func contains(offset: UInt64) -> Bool {
        offset >= startOffset && offset <= endOffset
    }

    /// Adds output bytes. The oldest bytes leave when the ring is full.
    public mutating func append(_ bytes: [UInt8]) {
        endOffset += UInt64(bytes.count)
        var input = bytes[...]
        // Only the newest `capacity` bytes can stay.
        if input.count > capacity { input = input.suffix(capacity) }
        let room = capacity - storage.count
        if room > 0 {
            let direct = input.prefix(room)
            storage.append(contentsOf: direct)
            input = input.dropFirst(direct.count)
        }
        // The ring is full: overwrite the oldest bytes, in at most two block copies.
        while !input.isEmpty {
            let run = min(input.count, capacity - head)
            storage.replaceSubrange(head..<(head + run), with: input.prefix(run))
            input = input.dropFirst(run)
            head = (head + run) % capacity
        }
    }

    /// Reads up to `maxCount` bytes from an absolute offset.
    /// Returns `nil` when the ring does not hold the byte at `offset` any more, or when the offset is above the end.
    public func read(from offset: UInt64, maxCount: Int) -> [UInt8]? {
        guard contains(offset: offset) else { return nil }
        let position = Int(offset - startOffset)
        let length = min(max(0, maxCount), storage.count - position)
        guard length > 0 else { return [] }
        var out: [UInt8] = []
        out.reserveCapacity(length)
        let first = (head + position) % storage.count
        let firstRun = min(length, storage.count - first)
        out.append(contentsOf: storage[first..<(first + firstRun)])
        if firstRun < length { out.append(contentsOf: storage[0..<(length - firstRun)]) }
        return out
    }

    /// The newest bytes, `maxCount` at most.
    public func tail(maxCount: Int) -> [UInt8] {
        let length = min(max(0, maxCount), storage.count)
        return read(from: endOffset - UInt64(length), maxCount: length) ?? []
    }
}

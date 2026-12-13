// A first-in first-out queue of byte chunks. The pump takes slices from it without a copy.

/// The output bytes that wait for the terminal.
///
/// Guarantees:
/// - It returns the bytes in the order of `append`.
/// - `take` returns a slice of one stored chunk. It copies no byte.
nonisolated struct TerminalByteQueue {
    private var chunks: [[UInt8]] = []
    /// The index of the first chunk that still holds bytes.
    private var head = 0
    /// The count of bytes of `chunks[head]` that `take` already returned.
    private var headOffset = 0
    /// The count of stored bytes.
    private(set) var count = 0

    /// `true` when no byte waits.
    var isEmpty: Bool { count == 0 }

    /// Adds a chunk at the end. An empty chunk changes nothing.
    mutating func append(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        chunks.append(bytes)
        count += bytes.count
    }

    /// Removes and returns at most `limit` bytes from the front. The slice never crosses a chunk border.
    mutating func take(limit: Int) -> ArraySlice<UInt8> {
        guard limit > 0, head < chunks.count else { return [] }
        let chunk = chunks[head]
        let end = min(chunk.count, headOffset + limit)
        let slice = chunk[headOffset..<end]
        count -= slice.count
        if end == chunk.count {
            chunks[head] = []
            head += 1
            headOffset = 0
            compact()
        } else {
            headOffset = end
        }
        return slice
    }

    /// Removes each byte. Returns the count of removed bytes.
    @discardableResult
    mutating func removeAll() -> Int {
        let removed = count
        chunks.removeAll(keepingCapacity: false)
        head = 0
        headOffset = 0
        count = 0
        return removed
    }

    /// The count of chunk slots that stay before the array shrinks. Reason: a shrink costs a copy of the live part.
    private static let compactThreshold = 64

    private mutating func compact() {
        guard head >= Self.compactThreshold, head * 2 >= chunks.count else { return }
        chunks.removeFirst(head)
        head = 0
    }
}

/// A buffer with a fixed capacity that drops its oldest element when it is full.
///
/// Append is O(1). The memory never grows above `capacity` elements.
/// `baseIndex` counts the dropped elements, so a view can keep a stable index for each element (a line number).
public struct RingBuffer<Element> {
    /// The largest count of elements. At least 1.
    public let capacity: Int
    private var storage: [Element] = []
    /// The position of the oldest element in `storage`, when the buffer is full.
    private var head = 0
    /// The count of elements that the buffer dropped. It is the stable index of the oldest element that it holds.
    public private(set) var baseIndex = 0

    /// Creates an empty buffer. A capacity below 1 becomes 1.
    public init(capacity: Int) {
        self.capacity = Swift.max(1, capacity)
    }

    /// Adds one element. Returns `true` when the buffer dropped its oldest element to make room.
    @discardableResult
    public mutating func append(_ element: Element) -> Bool {
        if storage.count < capacity {
            storage.append(element)
            return false
        }
        storage[head] = element
        head = (head + 1) % capacity
        baseIndex += 1
        return true
    }

    /// Adds each element of a sequence. Returns the count of dropped elements.
    @discardableResult
    public mutating func append(contentsOf elements: some Sequence<Element>) -> Int {
        var dropped = 0
        for element in elements where append(element) { dropped += 1 }
        return dropped
    }

    /// Removes each element. `baseIndex` moves past them, so stable indexes stay unique.
    public mutating func removeAll() {
        baseIndex += storage.count
        storage.removeAll(keepingCapacity: true)
        head = 0
    }

    /// The element with a stable index, or `nil` when the buffer dropped it or it does not exist yet.
    public func element(atStableIndex index: Int) -> Element? {
        let position = index - baseIndex
        guard position >= 0, position < storage.count else { return nil }
        return self[position]
    }
}

extension RingBuffer: RandomAccessCollection {
    public var startIndex: Int { 0 }
    public var endIndex: Int { storage.count }

    /// The element at a position from 0 (the oldest) to `count - 1` (the newest).
    public subscript(position: Int) -> Element {
        precondition(position >= 0 && position < storage.count, "RingBuffer index out of range")
        return storage[(head + position) % storage.count]
    }
}

extension RingBuffer: Sendable where Element: Sendable {}

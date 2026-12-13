// The data side of the timeline view: the line type with its parser, the feed that a link task fills,
// the ring buffer of the view, and the stick-to-bottom rule. No type here touches AppKit.
import Foundation
import OrchCore
import Synchronization

/// One line of the timeline of an agent: one transcript event.
public nonisolated struct TimelineEntry: Sendable, Equatable {
    /// The time of the event in ms since the Unix epoch, or `nil` when the line gives none.
    public var tsMs: Int64?
    /// The kind of the event, for example `Edit`, `Bash`, `Text`, `User`.
    public var kind: String
    /// The summary of the event, as one line.
    public var text: String

    /// Creates an entry.
    public init(tsMs: Int64? = nil, kind: String, text: String) {
        self.tsMs = tsMs
        self.kind = kind
        self.text = text
    }

    /// The largest count of Unicode scalars of the summary of one entry. A scalar has at most 4 bytes in UTF-8.
    /// Reason: a row has a fixed height and no line wrap, and 10,000 entries must stay below 48 MB in the worst case.
    public static let maxTextLength = 1_024
    /// The largest count of Unicode scalars of the kind of one entry. Reason: the width of the kind column.
    public static let maxKindLength = 16
    /// The largest count of bytes that one entry can hold: the struct, the kind and the text, each cut with "...".
    public static let maxByteCount = MemoryLayout<TimelineEntry>.size + 4 * (maxKindLength + maxTextLength) + 6
    /// The kind of a line that is not a JSON object.
    public static let rawKind = "raw"
    /// The deepest JSON nesting that the parser reads. Reason: a timeline line is flat; deep input is hostile.
    static let maxDepth = 16

    /// Parses one line of a `timeline` stream.
    ///
    /// The line is one JSON object. The parser reads `ts_ms` (integer), `kind` (string) and `text` (string) by name
    /// and ignores each other field, so a newer daemon can add fields.
    /// A line that is not a JSON object shows as it is, with the kind `raw`. The parser never fails.
    ///
    /// Version note: orch protocol 1 does not fix the fields of a timeline line at the time of this build.
    /// This parser is the one place to change when the protocol document fixes them.
    public static func parse(_ line: LineSplitter.Line) -> TimelineEntry {
        guard let value = try? JSONValue.parse(line.text, maxDepth: maxDepth), case .object(let members) = value else {
            return TimelineEntry(kind: rawKind, text: Format.activity(line.text, limit: maxTextLength))
        }
        let kind = members["kind"]?.stringValue ?? ""
        let text = members["text"]?.stringValue ?? members["summary"]?.stringValue ?? ""
        return TimelineEntry(
            tsMs: members["ts_ms"]?.intValue,
            kind: kind.isEmpty ? "event" : String(Format.activity(kind, limit: maxKindLength)),
            text: Format.activity(text, limit: maxTextLength))
    }

    /// An estimate of the bytes that the entry holds. The memory tests use it.
    public var byteCount: Int {
        MemoryLayout<TimelineEntry>.size + kind.utf8.count + text.utf8.count
    }
}

/// The entry point of timeline bytes. A link task calls it off the main actor; the view takes the result
/// one time for each display frame.
///
/// Guarantees:
/// - Each method is safe to call from each thread.
/// - The memory has a bound: at most `capacity` entries wait. When more arrive, the oldest ones drop.
/// - `append(bytes:)` takes each byte at once, so the stream never waits for the view.
public nonisolated final class TimelineFeed: Sendable {
    /// What waits for the view.
    public struct Pending: Sendable, Equatable {
        /// `true` when the stream started again from a snapshot. The view then clears its lines first.
        public var cleared: Bool
        /// The new entries, oldest first.
        public var entries: [TimelineEntry]
        /// The count of entries that the feed dropped before the view took them.
        public var dropped: Int

        /// `true` when nothing waits.
        public var isEmpty: Bool { !cleared && entries.isEmpty && dropped == 0 }
    }

    private struct State: Sendable {
        var splitter = LineSplitter()
        var pending: RingBuffer<TimelineEntry>
        var cleared = false
        var dropped = 0
        /// `true` from the call of the wake handler to the next `take`. So one `take` has at most one wake call.
        var wakeSent = false
        var wake: (@Sendable () -> Void)?

        /// The handler to call after the lock is free, or `nil` when the consumer already knows.
        mutating func wakeIfNeeded() -> (@Sendable () -> Void)? {
            guard !wakeSent, let wake, !pending.isEmpty || cleared || dropped > 0 else { return nil }
            wakeSent = true
            return wake
        }
    }

    private let state: Mutex<State>

    /// The count of lines that the view of one agent keeps.
    public static let defaultCapacity = 10_000

    /// The largest count of entries that wait.
    public let capacity: Int

    /// Creates an empty feed.
    public init(capacity: Int = TimelineFeed.defaultCapacity) {
        self.capacity = max(1, capacity)
        self.state = Mutex(State(pending: RingBuffer(capacity: max(1, capacity))))
    }

    /// Adds bytes of the stream. The bytes can end at any place of a line.
    /// - Returns: the count of bytes that the feed took. It is always the whole input.
    @discardableResult
    public func append(bytes: [UInt8]) -> Int {
        let wake = state.withLock { state -> (@Sendable () -> Void)? in
            for line in state.splitter.append(bytes) {
                if state.pending.append(TimelineEntry.parse(line)) { state.dropped += 1 }
            }
            return state.wakeIfNeeded()
        }
        wake?()
        return bytes.count
    }

    /// Adds entries that are already parsed.
    public func append(entries: [TimelineEntry]) {
        let wake = state.withLock { state -> (@Sendable () -> Void)? in
            state.dropped += state.pending.append(contentsOf: entries)
            return state.wakeIfNeeded()
        }
        wake?()
    }

    /// The stream starts again from a snapshot: each entry that waits is void, and the view must clear its lines.
    public func reset() {
        let wake = state.withLock { state -> (@Sendable () -> Void)? in
            state.splitter = LineSplitter()
            state.pending.removeAll()
            state.cleared = true
            state.dropped = 0
            return state.wakeIfNeeded()
        }
        wake?()
    }

    /// Takes each entry that waits. The feed is empty after the call.
    public func take() -> Pending {
        state.withLock { state in
            let result = Pending(cleared: state.cleared, entries: Array(state.pending), dropped: state.dropped)
            state.pending.removeAll()
            state.cleared = false
            state.dropped = 0
            state.wakeSent = false
            return result
        }
    }

    /// Sets the handler that the feed calls when entries start to wait. The call comes from the thread that appends,
    /// with no lock held, at most one time between 2 calls of `take`.
    public func setWakeHandler(_ handler: (@Sendable () -> Void)?) {
        state.withLock { state in
            state.wake = handler
            state.wakeSent = false
        }
    }

    /// `true` when `take` has work.
    public var hasPending: Bool {
        state.withLock { !$0.pending.isEmpty || $0.cleared || $0.dropped > 0 }
    }
}

/// The lines of one timeline view: a ring buffer with a fixed capacity.
public nonisolated struct TimelineBuffer: Sendable {
    /// What a table must do after `apply`.
    public struct Change: Sendable, Equatable {
        /// `true` when the table must load each row again.
        public var reloadAll: Bool
        /// The count of rows that left the top of the table.
        public var removedFromTop: Int
        /// The count of rows that are new at the bottom of the table.
        public var appended: Int

        /// `true` when the table does not change.
        public var isEmpty: Bool { !reloadAll && removedFromTop == 0 && appended == 0 }
    }

    private var lines: RingBuffer<TimelineEntry>

    /// The share of the capacity above which one batch loads the table again.
    /// Reason: a row update for each line costs more than one reload when the batch is large.
    static let reloadDivisor = 4

    /// Creates an empty buffer.
    public init(capacity: Int = TimelineFeed.defaultCapacity) {
        lines = RingBuffer(capacity: capacity)
    }

    /// The largest count of lines.
    public var capacity: Int { lines.capacity }
    /// The count of lines.
    public var count: Int { lines.count }
    /// The count of lines that left the buffer since its start. It is the stable line number of the first row.
    public var droppedCount: Int { lines.baseIndex }

    /// The line of a row, from 0 (the oldest) to `count - 1`. `nil` when the row is out of range.
    public func entry(at row: Int) -> TimelineEntry? {
        row >= 0 && row < lines.count ? lines[row] : nil
    }

    /// Adds the entries of the feed and says what the table must do.
    public mutating func apply(_ pending: TimelineFeed.Pending) -> Change {
        var change = Change(reloadAll: false, removedFromTop: 0, appended: 0)
        if pending.cleared {
            lines.removeAll()
            change.reloadAll = true
        }
        // When more entries arrive than the buffer holds, only the newest ones count.
        let entries = pending.entries.suffix(lines.capacity)
        let before = lines.count
        let removed = lines.append(contentsOf: entries)
        change.removedFromTop = change.reloadAll ? 0 : min(removed, before)
        change.appended = change.reloadAll ? lines.count : entries.count
        if !change.reloadAll, entries.count > lines.capacity / TimelineBuffer.reloadDivisor {
            change.reloadAll = true
        }
        return change
    }

    /// An estimate of the bytes that the lines hold.
    public var byteCount: Int {
        lines.reduce(0) { $0 + $1.byteCount }
    }
}

/// The stick-to-bottom rule of the timeline view.
///
/// The view follows new lines only while the user is at the bottom. A scroll up stops the follow mode.
/// The count of lines that arrived since then shows in a pill; a click on it turns the follow mode on.
public nonisolated struct TimelineFollow: Sendable, Equatable {
    /// `true` while the view scrolls to each new line.
    public private(set) var isFollowing = true
    /// The count of lines that arrived while the follow mode was off.
    public private(set) var unseen = 0

    /// Creates the rule in the follow mode.
    public init() {}

    /// The distance from the bottom, in points, below which the user counts as "at the bottom".
    /// Reason: one row, so a partly visible last row still follows.
    public static let threshold = Tokens.Size.timelineRowHeight

    /// The user scrolled. `distanceFromBottom` is the height of the content below the visible part.
    public mutating func userScrolled(distanceFromBottom: CGFloat) {
        if distanceFromBottom <= TimelineFollow.threshold {
            isFollowing = true
            unseen = 0
        } else {
            isFollowing = false
        }
    }

    /// New lines arrived.
    public mutating func appended(_ count: Int) {
        if !isFollowing { unseen += max(0, count) }
    }

    /// The view was cleared. The follow mode is on again.
    public mutating func reset() {
        isFollowing = true
        unseen = 0
    }

    /// The user asked for the newest line.
    public mutating func resume() {
        isFollowing = true
        unseen = 0
    }
}

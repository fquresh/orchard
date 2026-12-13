import Foundation
import OrchCore
import Synchronization

/// What one `poll` of a timeline cursor found.
public struct TimelinePoll: Sendable, Equatable {
    /// The new events, oldest first. After a restart: the newest events of the whole timeline.
    public var events: [TimelineEvent]
    /// `true` when `events` replace the timeline: the first poll, a transcript that started again, or a gap.
    public var restarted: Bool
    /// `true` when the transcript is gone and will not return.
    public var ended: Bool
    /// The count of damaged lines that the cursor skipped in this poll.
    public var damaged: Int

    /// Creates the value.
    public init(events: [TimelineEvent] = [], restarted: Bool = false, ended: Bool = false, damaged: Int = 0) {
        self.events = events
        self.restarted = restarted
        self.ended = ended
        self.damaged = damaged
    }
}

/// The reader of the timeline of one agent for one stream.
///
/// The first `poll` returns the backfill: the newest `TimelineStreamProvider.backfillEvents` events, with `restarted` set.
/// Each later `poll` returns the events that came after the last one. The provider calls it from one task at a time.
public protocol TimelineCursor: Sendable {
    /// Reads what is new. It never throws: a fault gives an empty poll.
    func poll() async -> TimelinePoll
}

/// The place that gives the transcript events of agents.
public protocol TimelineSource: Sendable {
    /// Opens a cursor for an agent, or returns `nil` when no transcript exists for it.
    func openCursor(entityID: String) async -> (any TimelineCursor)?
}

/// The first source that has a transcript for the agent wins. The order of the list is the order of the check.
public struct CompositeTimelineSource: TimelineSource {
    private let sources: [any TimelineSource]

    /// Creates the source.
    public init(_ sources: [any TimelineSource]) {
        self.sources = sources
    }

    public func openCursor(entityID: String) async -> (any TimelineCursor)? {
        for source in sources {
            if let cursor = await source.openCursor(entityID: entityID) { return cursor }
        }
        return nil
    }
}

// MARK: - Adapter snapshots

/// A timeline from the snapshot of an adapter, for example `ClaudeCodeAdapter.timeline(entityID:)`.
///
/// The adapter keeps the newest 200 events. The cursor reads that list and returns what is new.
public struct SnapshotTimelineSource: TimelineSource {
    private let read: @Sendable (String) async -> TimelineSnapshot?

    /// Creates the source. `read` gives the snapshot of an agent, or `nil` when the adapter has no transcript for it.
    public init(read: @escaping @Sendable (String) async -> TimelineSnapshot?) {
        self.read = read
    }

    public func openCursor(entityID: String) async -> (any TimelineCursor)? {
        guard await read(entityID) != nil else { return nil }
        return SnapshotTimelineCursor(read: { [read] in await read(entityID) })
    }
}

/// The cursor of a `SnapshotTimelineSource`.
final class SnapshotTimelineCursor: TimelineCursor {
    private struct State {
        var generation: Int?
        var nextSeq: Int64 = 1
    }

    private let read: @Sendable () async -> TimelineSnapshot?
    private let state = Mutex(State())

    init(read: @escaping @Sendable () async -> TimelineSnapshot?) {
        self.read = read
    }

    func poll() async -> TimelinePoll {
        guard let snapshot = await read() else { return TimelinePoll(ended: true) }
        let backfill = TimelineStreamProvider.backfillEvents
        return state.withLock { state in
            let first = state.generation == nil
            let restarted = first || state.generation != snapshot.generation
                // The adapter dropped events that this cursor did not read yet.
                || (snapshot.events.first.map { $0.seq > state.nextSeq } ?? false)
            state.generation = snapshot.generation
            let expected = state.nextSeq
            state.nextSeq = snapshot.nextSeq
            if restarted { return TimelinePoll(events: Array(snapshot.events.suffix(backfill)), restarted: true) }
            return TimelinePoll(events: snapshot.events.filter { $0.seq >= expected })
        }
    }
}

// MARK: - Transcript files

/// The rules that turn the lines of one transcript format into timeline events.
public protocol TimelineLineMapper: Sendable {
    /// The events of one line, oldest first, with `seq` 0. The cursor numbers them. A line with no event gives `[]`.
    mutating func map(_ line: JSONValue) -> [TimelineEvent]
}

/// The mapper of Claude Code transcripts. It reuses the state of the Claude adapter, so the events equal its timeline.
// `ClaudeTranscriptState` holds only value types, but it does not declare `Sendable`. A mapper has one owner (its cursor), under a lock.
public struct ClaudeTimelineMapper: TimelineLineMapper, @unchecked Sendable {
    private var state = ClaudeTranscriptState()

    /// Creates the mapper.
    public init() {}

    public mutating func map(_ line: JSONValue) -> [TimelineEvent] {
        let before = state.nextSeq
        state.apply(ClaudeTranscriptParser.parse(line))
        let count = Int(state.nextSeq - before)
        guard count > 0 else { return [] }
        return state.timeline.suffix(count).map {
            var event = $0
            event.seq = 0
            return event
        }
    }
}

/// The mapper of a session log format that the daemon reads with a `SessionLineParser`: pi, omp and others.
public struct SessionTimelineMapper<Parser: SessionLineParser>: TimelineLineMapper {
    /// The most tool names that the mapper remembers to name a result. Reason: a result comes soon after its call.
    static var maxOpenCalls: Int { 256 }

    private var parser: Parser
    private var toolNames: [String: String] = [:]

    /// Creates the mapper.
    public init(parser: Parser) {
        self.parser = parser
    }

    public mutating func map(_ line: JSONValue) -> [TimelineEvent] {
        guard let parsed = parser.parse(line) else { return [] }
        var events: [TimelineEvent] = []
        for fact in parsed.facts {
            guard case .progress(let progress) = fact else { continue }
            switch progress {
            case .prompt(let text):
                events.append(TimelineEvent(seq: 0, kind: .userPrompt, tsMs: parsed.atMs, text: Self.cut(text)))
            case .assistantText(let text):
                events.append(TimelineEvent(seq: 0, kind: .assistantText, tsMs: parsed.atMs, text: Self.cut(text)))
            case .toolCall(let id, let name, let input):
                if toolNames.count >= Self.maxOpenCalls { toolNames.removeAll() }
                toolNames[id] = name
                let argument = ClaudeTranscriptParser.mainArgument(tool: name, input: UntrustedObject(input))
                events.append(
                    TimelineEvent(seq: 0, kind: .toolCall, tsMs: parsed.atMs, tool: name, argument: argument, callID: id))
            case .toolResult(let id, let isError, _, _):
                events.append(
                    TimelineEvent(
                        seq: 0, kind: .toolResult, tsMs: parsed.atMs, tool: toolNames.removeValue(forKey: id), callID: id,
                        isError: isError))
            case .thinking, .context, .contextLimit, .turnEnded, .apiError, .planSnapshot:
                continue
            }
        }
        return events
    }

    private static func cut(_ text: String) -> String {
        text.count <= TimelineEvent.maxTextLength ? text : String(text.prefix(TimelineEvent.maxTextLength))
    }
}

/// The format of one transcript file: how to make the mapper of a new read.
public struct TimelineTranscriptFormat: Sendable {
    let makeMapper: @Sendable () -> any TimelineLineMapper

    /// Creates a format from a mapper factory.
    public init(makeMapper: @escaping @Sendable () -> any TimelineLineMapper) {
        self.makeMapper = makeMapper
    }

    /// The Claude Code transcript.
    public static let claudeCode = TimelineTranscriptFormat { ClaudeTimelineMapper() }
    /// The session file of pi and of omp (oh-my-pi).
    public static let pi = TimelineTranscriptFormat { SessionTimelineMapper(parser: PiLineParser()) }
}

/// Where the transcript of an agent is, and its format.
public struct TranscriptLocation: Sendable, Equatable {
    /// The path of the JSON Lines file.
    public var path: String
    /// The index of the format in the list of the source.
    public var formatIndex: Int

    /// Creates the value.
    public init(path: String, formatIndex: Int = 0) {
        self.path = path
        self.formatIndex = formatIndex
    }
}

/// A timeline read straight from a transcript file with `TranscriptTail`.
///
/// Each cursor reads the file alone, so one stream cannot disturb another. A damaged line is skipped and counted.
/// A large file is read from its last `startTailBytes` bytes.
public struct TranscriptTimelineSource: TimelineSource {
    /// The bytes at the end of a file that a new cursor reads for the backfill. Reason: it equals the tail of the adapters.
    public static let startTailBytes: Int64 = 8 * 1_048_576
    private let formats: [TimelineTranscriptFormat]
    private let locate: @Sendable (String) async -> TranscriptLocation?

    /// Creates the source. `locate` gives the file of an agent, or `nil`. `formats` is the list that `formatIndex` points into.
    public init(formats: [TimelineTranscriptFormat], locate: @escaping @Sendable (String) async -> TranscriptLocation?) {
        self.formats = formats
        self.locate = locate
    }

    public func openCursor(entityID: String) async -> (any TimelineCursor)? {
        guard let location = await locate(entityID), formats.indices.contains(location.formatIndex) else { return nil }
        var info = stat()
        guard stat(location.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let size = Int64(info.st_size)
        let start = max(0, size - Self.startTailBytes)
        return TranscriptFileCursor(path: location.path, start: start, format: formats[location.formatIndex])
    }
}

/// The cursor of a `TranscriptTimelineSource`.
final class TranscriptFileCursor: TimelineCursor {
    /// The most bytes that one poll reads. Reason: a poll must end soon. A larger gap needs more polls or a restart.
    static let pollBudgetBytes = 4 * 1_048_576

    private struct State {
        var tail: TranscriptTail
        var mapper: any TimelineLineMapper
        var nextSeq: Int64 = 1
        var first = true
        var damagedReported = 0
    }

    private let format: TimelineTranscriptFormat
    private let state: Mutex<State>

    init(path: String, start: Int64, format: TimelineTranscriptFormat) {
        self.format = format
        state = Mutex(
            State(tail: start > 0 ? TranscriptTail(path: path, startingAt: start) : TranscriptTail(path: path), mapper: format.makeMapper()))
    }

    func poll() async -> TimelinePoll {
        // The read is blocking file I/O: it runs off the cooperative pool.
        await offloaded { self.pollNow() }
    }

    private func pollNow() -> TimelinePoll {
        let backfill = TimelineStreamProvider.backfillEvents
        return state.withLock { state in
            var tail = state.tail
            var mapper = state.mapper
            var nextSeq = state.nextSeq
            var restarted = state.first
            var events: [TimelineEvent] = []
            let makeMapper = format.makeMapper
            var budget = Self.pollBudgetBytes
            while budget > 0 {
                let before = tail.offset
                let step = tail.step(
                    maxBytes: min(budget, TranscriptTail.chunkBytes * 16),
                    onRestart: {
                        restarted = true
                        events = []
                        nextSeq = 1
                        mapper = makeMapper()
                    },
                    onLine: { line in
                        for var event in mapper.map(line) {
                            event.seq = nextSeq
                            nextSeq += 1
                            events.append(event)
                            // Only the newest events can matter: a longer run is cut as it grows.
                            if events.count > 4 * backfill { events.removeFirst(events.count - backfill) }
                        }
                    })
                budget -= Int(max(1, tail.offset - before))
                if step != .moreToRead { break }
            }
            state.tail = tail
            state.mapper = mapper
            state.nextSeq = nextSeq
            state.first = false
            let damaged = tail.stats.damaged + tail.stats.dropped
            let newDamaged = damaged - state.damagedReported
            state.damagedReported = damaged
            // A run longer than the backfill cannot be shown in order: the new events replace the timeline.
            if events.count > backfill {
                restarted = true
                events = Array(events.suffix(backfill))
            }
            return TimelinePoll(events: events, restarted: restarted, damaged: newDamaged)
        }
    }
}

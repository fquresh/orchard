/// The number of one accepted connection of a `ServerHub`.
public struct ConnectionID: Hashable, Comparable, Sendable, CustomStringConvertible {
    /// The number. It is unique in one hub.
    public let rawValue: UInt64

    /// Creates a connection number.
    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static func < (lhs: ConnectionID, rhs: ConnectionID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String { "conn#\(rawValue)" }
}

/// The daemon side of one connection: the preface, the frame limits, the handshake phase, the liveness and the send order.
///
/// It holds no state of the daemon. Its owner, the `ServerHub`, holds the store, the commands and the streams,
/// and acts on the events that `receive` returns.
///
/// Guarantees:
/// - Bytes of a peer never stop the daemon: each fault becomes an event or an `error` message.
/// - A wrong preface gives `notOrch`, and the session writes nothing.
/// - Outbound control frames leave in their order, before bulk frames.
public struct ServerSession: Sendable {
    /// The phase of the connection.
    public enum Phase: Sendable, Equatable {
        /// The session waits for the 8-byte preface of the client.
        case preface
        /// The session waits for `hello`.
        case hello
        /// `hello` arrived. The owner answers with `welcome`, or it closes.
        case welcoming
        /// `welcome` went into the queue. Each message of the protocol is legal.
        case open
        /// The connection ended. The session ignores each input.
        case closed
    }

    /// What the owner must act on.
    public enum Event: Sendable, Equatable {
        /// The `hello` of the client. The session reads no more frames until the owner calls `welcome`.
        case hello(Hello)
        /// A legal control message of the client: `cmd`, `stream.open`, `stream.credit`, `stream.resize`, `stream.close`, `ping` or `bye`.
        case control(ControlMessage)
        /// An `INPUT` frame of a stream.
        case input(StreamFrame)
        /// A control message with a type that this build does not know. It arrives one time for each type.
        /// The name holds the first 64 bytes of the type only, and the session reports 64 names at most.
        case unknownType(String)
        /// A protocol error. The owner closes with `bye` and `protocol_error`.
        case violation(String)
        /// The peer does not speak this protocol. The owner closes and sends nothing.
        case notOrch
    }

    private let limits: Limits
    private let timing: Timing
    private let acceptedAt: Instant
    private var decoder: FrameDecoder
    private var scheduler = SendScheduler()
    private var prefaceAnswered = false
    private var welcomed = false
    /// The first `PeerText.maxBytes` bytes of each unknown type name that the session reported.
    private var loggedTypes: Set<String> = []
    /// The UTF-8 bytes of the names in `loggedTypes`.
    private var loggedTypeBytes = 0

    /// The most unknown type names that one session keeps. Reason: a newer client sends a few new types, not dozens.
    static let maxLoggedTypes = 64
    /// The most bytes of unknown type names that one session keeps. Reason: 64 names of 64 bytes.
    static let maxLoggedTypeBytes = 4_096

    /// The phase of the connection.
    public private(set) var phase: Phase = .preface
    /// The time of the last frame of the client.
    public private(set) var lastFrameAt: Instant

    /// Creates the session of a connection that the listener accepted at `now`.
    public init(limits: Limits = .standard, timing: Timing = .standard, now: Instant) {
        self.limits = limits
        self.timing = timing
        self.acceptedAt = now
        self.lastFrameAt = now
        self.decoder = FrameDecoder(
            expectPreface: true, maxControlPayload: limits.maxControlBeforeWelcome, maxStreamPayload: 0)
    }

    /// Handles bytes of the client. They can end at any place.
    /// The owner calls it with no bytes after `welcome`, to read the frames that waited.
    public mutating func receive(_ bytes: [UInt8], now: Instant) -> [Event] {
        guard phase != .closed else { return [] }
        decoder.append(bytes)
        var events: [Event] = []
        while phase != .closed, phase != .welcoming {
            let frame: Frame
            do {
                if !prefaceAnswered {
                    guard try decoder.consumePreface() else { break }
                    prefaceAnswered = true
                    phase = .hello
                    // The daemon answers a correct preface with the same 8 bytes.
                    scheduler.enqueueControl(OrchProtocol.preface, counted: false)
                }
                guard let next = try decoder.next() else { break }
                frame = next
            } catch {
                phase = .closed
                events.append(error == .badPreface ? .notOrch : .violation("frame error: \(error)"))
                break
            }
            lastFrameAt = now
            handle(frame, into: &events)
        }
        return events
    }

    /// Accepts the client: raises the frame limits and puts `welcome` and the complete sync into the queue in one step.
    public mutating func welcome(_ welcome: Welcome, sync: [ControlMessage]) {
        guard phase == .welcoming else { return }
        phase = .open
        welcomed = true
        decoder.maxControlPayload = limits.maxControl
        decoder.maxStreamPayload = StreamFrameHeader.size + limits.maxChunk
        scheduler.enqueueControl(ControlMessage.welcome(welcome).encodedFrame(), counted: false)
        // The frames of a sync do not count for the queue limit: a large state must not drop its own reader.
        for message in sync { scheduler.enqueueControl(message.encodedFrame(), counted: false) }
    }

    /// Puts a control message at the end of the queue.
    public mutating func send(_ message: ControlMessage) {
        sendEncoded(message.encodedFrame())
    }

    /// Puts an encoded control frame at the end of the queue. The owner encodes a `delta` one time for each client.
    public mutating func sendEncoded(_ frame: [UInt8]) {
        guard phase == .open else { return }
        scheduler.enqueueControl(frame, counted: true)
    }

    /// Says that a stream can have a bulk frame: it got data or credit.
    public mutating func markStreamReady(_ sid: UInt32) {
        guard phase == .open else { return }
        scheduler.markReady(sid)
    }

    /// Removes a stream from the send order.
    public mutating func removeStream(_ sid: UInt32) {
        scheduler.remove(sid)
    }

    /// Returns the next bytes for the socket, or `nil`. Control frames go first, then one bulk frame of each ready stream in turn.
    /// - Parameter bulk: makes one stream frame for a `sid`, or returns `nil` when the stream has no data or no credit.
    public mutating func nextOutbound(bulk: (UInt32) -> [UInt8]?) -> [UInt8]? {
        guard phase != .closed else { return nil }
        return scheduler.next(bulk: bulk)
    }

    /// `true` when `nextOutbound` can have bytes.
    public var hasOutbound: Bool { phase != .closed && scheduler.hasWork }

    /// The byte count of the control frames that wait, without the frames of the sync.
    public var queuedControlBytes: Int { scheduler.countedControlBytes }

    /// `true` when the client reads too slowly: more control bytes wait than the queue limit.
    public var isOverLimit: Bool { scheduler.countedControlBytes > limits.controlQueue }

    /// The time at which the connection ends when no frame arrives: the handshake timeout, then the dead time.
    public var deadline: Instant? {
        switch phase {
        case .preface, .hello, .welcoming: return acceptedAt + timing.handshakeTimeout
        case .open: return lastFrameAt + timing.deadAfter
        case .closed: return nil
        }
    }

    /// `true` when `deadline` is at or before `now`.
    public func isExpired(now: Instant) -> Bool {
        deadline.map { now >= $0 } ?? false
    }

    /// Ends the session and returns the last bytes for the socket.
    ///
    /// Before `welcome`, they are the preface answer when it did not go out yet, then `final`.
    /// After `welcome`, they are only `final`: each frame that waited is dropped.
    /// With no correct preface of the client, the result is empty.
    public mutating func close(final: ControlMessage?) -> [UInt8] {
        var out: [UInt8] = []
        if !welcomed {
            while let bytes = scheduler.next(bulk: { _ in nil }) { out.append(contentsOf: bytes) }
        }
        if let final, prefaceAnswered { out.append(contentsOf: final.encodedFrame()) }
        scheduler = SendScheduler()
        phase = .closed
        return out
    }

    private mutating func fail(_ text: String, into events: inout [Event]) {
        phase = .closed
        events.append(.violation(text))
    }

    private mutating func handle(_ frame: Frame, into events: inout [Event]) {
        switch frame.kind {
        case .stream:
            guard let streamFrame = StreamFrame(payload: frame.payload) else {
                fail("a stream frame with a bad header", into: &events)
                return
            }
            guard streamFrame.header.type == .input else {
                fail("a client can send only INPUT stream frames", into: &events)
                return
            }
            events.append(.input(streamFrame))
        case .control:
            let message: ControlMessage
            do {
                message = try ControlMessage.decode(payload: frame.payload)
            } catch {
                switch error {
                case .malformed(let text):
                    fail("bad control message: \(text)", into: &events)
                case .badMessage(let fault):
                    if phase == .open {
                        send(.error(ErrorMessage(code: .badMessage, msg: fault.description)))
                    } else {
                        fail("bad hello: \(fault)", into: &events)
                    }
                }
                return
            }
            handle(message, into: &events)
        }
    }

    private mutating func handle(_ message: ControlMessage, into events: inout [Event]) {
        if phase == .hello {
            switch message {
            case .hello(let hello):
                phase = .welcoming
                events.append(.hello(hello))
            case .bye:
                // The client left before `welcome`, for example because its machine goes to sleep.
                phase = .closed
                events.append(.control(message))
            default:
                fail("'\(PeerText.log(message.type))' before hello", into: &events)
            }
            return
        }
        switch message {
        case .cmd, .streamOpen, .streamCredit, .streamResize, .streamClose, .ping, .bye:
            events.append(.control(message))
        case .unrecognized(let type, _):
            // The set has a bound of names and of bytes, so a peer cannot fill the memory with type names.
            let name = PeerText.cut(type)
            guard loggedTypes.count < Self.maxLoggedTypes, loggedTypeBytes + name.utf8.count <= Self.maxLoggedTypeBytes,
                loggedTypes.insert(name).inserted
            else { return }
            loggedTypeBytes += name.utf8.count
            events.append(.unknownType(name))
        case .hello, .welcome, .reject, .syncBegin, .syncItems, .syncEnd, .delta, .cmdAck, .cmdResult, .streamOpened,
            .streamSize, .streamClosed, .pong, .error:
            send(.error(ErrorMessage(code: .badMessage, msg: "'\(message.type)' is not legal from a client")))
        }
    }
}

// The state of one terminal pane: the stream, the phase, the input rules and the pump.
import Observation
import OrchCore

/// What the user may do in a terminal pane.
public nonisolated enum TerminalAccess: Sendable, Equatable {
    /// Keys and paste go to the agent.
    case interactive
    /// The pane shows output only. Keys and paste do nothing.
    case readOnly

    /// The access for an agent. An agent with no `attach` capability gets `readOnly`.
    public static func access(for capabilities: [Capability]) -> TerminalAccess {
        capabilities.contains(.attach) ? .interactive : .readOnly
    }

    /// The mode of the stream request.
    var streamMode: StreamMode { self == .interactive ? .readWrite : .readOnly }
}

/// Where the pane is in the life of its stream.
public nonisolated enum TerminalPhase: Sendable, Equatable {
    /// No stream is open.
    case idle
    /// `stream.open` is on its way.
    case connecting
    /// The daemon sends the snapshot of the screen.
    case loading
    /// The pane shows the live output.
    case live
    /// The link dropped. The stream opens again by itself.
    case interrupted(inputMayBeLost: Bool)
    /// The stream ended for this reason.
    case closed(StreamCloseCode)

    /// `true` when input can reach the daemon.
    var acceptsInput: Bool {
        switch self {
        case .connecting, .loading, .live: return true
        case .idle, .interrupted, .closed: return false
        }
    }
}

/// The model of one `TerminalPane`.
///
/// Guarantees:
/// - Output bytes never touch observable state. A flood of output causes no SwiftUI update.
/// - The terminal gets output in short slices (see `TerminalPump`). The credit returns after the terminal took the bytes.
/// - Bytes that the terminal itself makes while it parses output (answers to report requests) never go to the daemon.
/// - A read-only pane sends no input.
@Observable
public final class TerminalPaneModel {
    /// The entity whose terminal the pane shows.
    public let target: EntityKey
    /// What the user may do.
    public let access: TerminalAccess
    /// Where the stream is.
    public private(set) var phase: TerminalPhase = .idle
    /// The size that the daemon uses, in cells. `nil` before the stream opens.
    public private(set) var remoteSize: (cols: Int, rows: Int)?
    /// A short message about input that did not go out, or `nil`.
    public private(set) var notice: String?

    /// Makes the pump of a stream from its two callbacks.
    typealias PumpFactory = (
        _ feed: @escaping (ArraySlice<UInt8>) -> Void, _ consumed: @escaping (Int) -> Void
    ) -> TerminalPump

    /// The largest paste or input burst in bytes. Reason: `Limits.maxPendingInput`; a larger paste must be a command.
    public static let maxInputBytes = Limits.standard.maxPendingInput
    /// The credit window of the pane in bytes. Reason: `Limits.window`, the measured control delay of 18 ms at this size.
    public static let window = Limits.standard.window

    @ObservationIgnored private let provider: any TerminalStreamProviding
    @ObservationIgnored private var control: (any TerminalStreamControlling)?
    @ObservationIgnored private var pump: TerminalPump?
    @ObservationIgnored private var sink: (any TerminalSink)?
    @ObservationIgnored private var feeding = false
    @ObservationIgnored private var lastSize: (cols: Int, rows: Int)?
    @ObservationIgnored private let makePump: PumpFactory

    /// Creates a pane model. It opens no stream before `viewSized` or `start`.
    public init(target: EntityKey, access: TerminalAccess, provider: any TerminalStreamProviding) {
        self.target = target
        self.access = access
        self.provider = provider
        self.makePump = { feed, consumed in TerminalPump(feed: feed, consumed: consumed) }
    }

    /// For tests: the pump has an injected clock and scheduler.
    init(
        target: EntityKey, access: TerminalAccess, provider: any TerminalStreamProviding,
        makePump: @escaping PumpFactory
    ) {
        self.target = target
        self.access = access
        self.provider = provider
        self.makePump = makePump
    }

    // MARK: - The view

    /// Connects the terminal view. The model feeds output to it.
    func bind(_ sink: any TerminalSink) {
        self.sink = sink
    }

    /// The view has a size in cells. The first call opens the stream. Each later call sends `stream.resize`.
    /// A closed stream stays closed until `reopen`.
    public func viewSized(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        if control == nil, phase == .idle {
            start(cols: cols, rows: rows)
        } else if lastSize?.cols != cols || lastSize?.rows != rows {
            // After a close the size is kept for `reopen`. Only `reopen` opens a closed stream again.
            lastSize = (cols, rows)
            control?.resize(cols: cols, rows: rows)
        }
    }

    /// Opens the stream with this size. It does nothing while a stream is open.
    public func start(cols: Int, rows: Int) {
        guard control == nil else { return }
        lastSize = (cols, rows)
        notice = nil
        phase = .connecting
        let pump = makePump(
            { [weak self] bytes in self?.feedTerminal(bytes) },
            { [weak self] count in self?.control?.consumed(count) })
        self.pump = pump
        let request = StreamRequest(
            kind: .term, target: target, cols: cols, rows: rows, mode: access.streamMode, window: Self.window)
        control = provider.openTerminalStream(request) { [weak self] event in self?.handle(event) }
    }

    /// Closes the stream and drops the output that waits. The pane shows no stream afterwards.
    public func stop() {
        control?.close()
        control = nil
        pump?.stop()
        pump = nil
        phase = .idle
    }

    /// Opens the stream again after it closed, with the last size.
    public func reopen() {
        guard isClosed, let size = lastSize else { return }
        stop()
        start(cols: size.cols, rows: size.rows)
    }

    private var isClosed: Bool {
        if case .closed = phase { return true }
        return false
    }

    // MARK: - Output

    /// Handles one event of the stream.
    func handle(_ event: StreamEvent) {
        switch event {
        case .opened(let info):
            remoteSize = (info.cols, info.rows)
            phase = (info.resumed || info.snapshot == .none) ? .live : .loading
            notice = nil
        case .reset:
            // Bytes that wait belong to the old screen. They count as consumed, so the credit returns.
            pump?.clear()
            sink?.clearScreen()
            phase = .loading
        case .output(let bytes):
            pump?.enqueue(bytes)
        case .snapshotComplete:
            phase = .live
        case .size(let cols, let rows):
            remoteSize = (cols, rows)
        case .interrupted(let inputMayBeLost):
            phase = .interrupted(inputMayBeLost: inputMayBeLost)
        case .closed(let code):
            control = nil
            pump?.stop()
            pump = nil
            phase = .closed(code)
        }
    }

    /// The counters of the pump, for tests and for the performance notes. All zero before the stream opens.
    var pumpStatsForTest: TerminalPump.Stats { pump?.stats ?? TerminalPump.Stats() }

    /// Gives bytes to the terminal. The pump calls it. While it runs, bytes from the terminal are replies, not input.
    func feedTerminal(_ bytes: ArraySlice<UInt8>) {
        feeding = true
        sink?.feed(bytes)
        feeding = false
    }

    // MARK: - Input

    /// Handles bytes that the terminal view produced: typed keys, paste, and mouse reports.
    ///
    /// The terminal also produces bytes when it answers a report request in the output (for example a cursor position
    /// request). Those bytes arrive while `feeding` is `true`. The pane drops them: a program that controls the output
    /// must not be able to type into the agent.
    func userInput(_ data: ArraySlice<UInt8>) {
        guard !feeding, access == .interactive, !data.isEmpty else { return }
        guard phase.acceptsInput, let control else {
            notice = "Input was not sent. The terminal is not connected."
            return
        }
        guard data.count <= Self.maxInputBytes else {
            notice = "Input was not sent. It is larger than \(Self.maxInputBytes / 1024) KiB. Use the prompt box."
            return
        }
        if control.sendInput(Array(data)) {
            notice = nil
        } else {
            notice = "Input was not sent. The link is busy or not live."
        }
    }
}

/// What the pane model needs from the terminal view.
protocol TerminalSink: AnyObject {
    /// Gives output bytes to the terminal parser.
    func feed(_ bytes: ArraySlice<UInt8>)
    /// Resets the screen and the scrollback.
    func clearScreen()
}

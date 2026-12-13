import OrchCore
import OrchTransport

/// The one `StreamProvider` of the daemon: it sends each stream to the provider of its kind.
///
/// `term` goes to the terminal provider and `timeline` goes to the timeline provider. Another kind is refused with `error`.
/// A kind with no provider is refused too. The router remembers which provider owns each open stream.
public actor StreamRouter: StreamProvider {
    private enum Owner {
        case term, timeline
    }

    private let term: TerminalStreamProvider?
    private let timeline: TimelineStreamProvider?
    private var owners: [String: Owner] = [:]

    /// Creates the router. Pass `nil` for a kind that this daemon does not serve.
    public init(term: TerminalStreamProvider?, timeline: TimelineStreamProvider?) {
        self.term = term
        self.timeline = timeline
    }

    public func open(_ request: ServerHub.StreamOpenRequest, sink: StreamSink) async -> ServerHub.StreamOpenResult {
        switch request.kind {
        case .term:
            guard let term else { return .refused(.error) }
            let result = await term.open(request, sink: sink)
            if case .opened = result { owners[request.stream] = .term }
            return result
        case .timeline:
            guard let timeline else { return .refused(.error) }
            let result = await timeline.open(request, sink: sink)
            if case .opened = result { owners[request.stream] = .timeline }
            return result
        case .unrecognized:
            return .refused(.error)
        }
    }

    public func input(stream: String, bytes: [UInt8]) async {
        switch owners[stream] {
        case .term?: await term?.input(stream: stream, bytes: bytes)
        case .timeline?: await timeline?.input(stream: stream, bytes: bytes)
        case nil: break
        }
    }

    public func resize(stream: String, cols: Int, rows: Int) async {
        switch owners[stream] {
        case .term?: await term?.resize(stream: stream, cols: cols, rows: rows)
        case .timeline?: await timeline?.resize(stream: stream, cols: cols, rows: rows)
        case nil: break
        }
    }

    public func snapshot(stream: String) async {
        switch owners[stream] {
        case .term?: await term?.snapshot(stream: stream)
        case .timeline?: await timeline?.snapshot(stream: stream)
        case nil: break
        }
    }

    public func close(stream: String) async {
        guard let owner = owners.removeValue(forKey: stream) else { return }
        switch owner {
        case .term: await term?.close(stream: stream)
        case .timeline: await timeline?.close(stream: stream)
        }
    }
}

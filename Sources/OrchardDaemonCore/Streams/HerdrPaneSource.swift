import Foundation
import OrchCore

/// The reply of herdr to a screen read.
enum HerdrRead: Sendable, Equatable {
    /// The screen text, with the revision that herdr gives for it.
    case screen(text: String, revision: UInt64?)
    /// The pane does not exist.
    case gone
    /// Each other fault. The text has no pane content.
    case failed(String)
}

/// The commands of the herdr CLI that a terminal stream uses.
///
/// Source: `herdr pane read|send-text|send-keys --help` of herdr 0.9.3 (protocol 22) and `herdr --skill`.
/// herdr gives no stream of raw bytes. It gives a rendered screen (`pane read --source visible --format ansi`) with a revision.
/// The key names `esc` and `ctrl+c` are in the herdr docs. The other names in `TerminalInputDecoder` follow the usual
/// names. herdr checks all keys before it writes any byte, so a wrong name fails and sends nothing.
struct HerdrPaneCLI: Sendable {
    /// The longest run time of one herdr call, in milliseconds. Reason: a call that takes longer holds a stream back.
    static let timeoutMs: Int64 = 3_000
    /// The most bytes of output that the runner keeps. Reason: a screen of 500 rows with colors is far below it.
    static let maxOutputBytes = 1_048_576

    let executable: String
    let runner: any ProcessRunner
    let environment: [String: String]

    private func arguments(_ pane: PaneKey, _ tail: [String]) -> [String] {
        (pane.session.isEmpty ? [] : ["--session", pane.session]) + tail
    }

    private func run(_ arguments: [String]) async -> ProcessResult {
        let request = ProcessRequest(
            executable: executable, arguments: arguments, environment: ProcessEnvironment.child(base: environment),
            timeoutMs: Self.timeoutMs, maxOutputBytes: Self.maxOutputBytes)
        let runner = runner
        return await offloaded { runner.run(request) }
    }

    func read(_ pane: PaneKey) async -> HerdrRead {
        let result = await run(arguments(pane, ["pane", "read", pane.pane, "--source", "visible", "--format", "ansi"]))
        switch result {
        case .exited(0, let stdout, _):
            return Self.parseRead(stdout)
        case .exited(let code, _, let stderr):
            return Self.isMissing(stderr) ? .gone : .failed("herdr exited with code \(code)")
        case .timedOut:
            return .failed("herdr did not answer in time")
        case .outputTooLarge:
            return .failed("herdr gave too much output")
        case .failedToStart(let reason):
            return .failed("herdr did not start: \(reason)")
        case .signaled(let signal):
            return .failed("herdr ended with signal \(signal)")
        case .unknownExit(let reason):
            return .failed("herdr result unknown: \(reason)")
        }
    }

    /// Sends one run of text or keys. Returns `true` when herdr took it.
    func send(_ pane: PaneKey, _ inputs: [PaneInput]) async -> Bool {
        for call in Self.calls(for: inputs) {
            guard case .exited(0, _, _) = await run(arguments(pane, call(pane.pane))) else { return false }
        }
        return true
    }

    /// One call for each run of text or keys, in the order of the input.
    static func calls(for inputs: [PaneInput]) -> [@Sendable (String) -> [String]] {
        var calls: [@Sendable (String) -> [String]] = []
        var keys: [String] = []
        func flushKeys() {
            guard !keys.isEmpty else { return }
            let run = keys
            keys = []
            calls.append { ["pane", "send-keys", $0] + run }
        }
        for input in inputs {
            switch input {
            case .key(let name):
                keys.append(name)
            case .text(let text):
                flushKeys()
                let literal = text.hasPrefix("-") ? ["--", text] : [text]
                calls.append { ["pane", "send-text", $0] + literal }
            }
        }
        flushKeys()
        return calls
    }

    /// The text and the revision of a `pane read` output. The CLI prints a JSON reply with the text in `result.read.text`.
    /// A reply that is not JSON is the text itself. Unverified against a live pane: see docs/streams.md.
    static func parseRead(_ stdout: [UInt8]) -> HerdrRead {
        let text = String(decoding: stdout, as: UTF8.self)
        guard text.utf8.first == UInt8(ascii: "{") else { return .screen(text: text, revision: nil) }
        guard let value = try? JSONValue.parse(text, maxDepth: 16) else { return .failed("herdr gave a reply that is not JSON") }
        for candidate in [value["result"]?["read"], value["read"], value] {
            if let screen = candidate?["text"]?.stringValue {
                let revision = candidate?["revision"]?.intValue.flatMap { $0 >= 0 ? UInt64($0) : nil }
                return .screen(text: screen, revision: revision)
            }
        }
        return .failed("herdr gave a reply with no screen text")
    }

    /// `true` when the error text of herdr says that the pane does not exist.
    static func isMissing(_ stderr: [UInt8]) -> Bool {
        let text = String(decoding: stderr.prefix(2_048), as: UTF8.self).lowercased()
        return ["pane_not_found", "pane not found", "no such pane", "not_found"].contains { text.contains($0) }
    }
}

/// The screen of one herdr pane as a feed. It polls the screen and turns each change into terminal bytes.
///
/// Guarantees:
/// - The feed makes an event only when `next` asks for it, so it holds one screen and nothing more.
/// - A screen snapshot shows the state after each `bytes` event that `next` gave before it.
/// - After `maxFailures` failed reads in a row, `next` returns `nil`.
actor HerdrPaneFeed: PaneFeed {
    /// The count of failed reads in a row that ends the feed. Reason: 5 reads at 150 ms are about 1 s of faults.
    static let maxFailures = 5

    private let cli: HerdrPaneCLI
    private let pane: PaneKey
    private let interval: Duration
    /// `nil` waits with `Task.sleep`. A test gives its own wait.
    private let sleep: (@Sendable (Duration) async -> Void)?
    private var lines: [String]
    private var revision: UInt64?
    private var size: (cols: Int, rows: Int)
    private var queued: PaneEvent?
    private var screenRequested = false
    private var closed = false
    private var failures = 0

    init(
        cli: HerdrPaneCLI, pane: PaneKey, lines: [String], revision: UInt64?, interval: Duration,
        sleep: (@Sendable (Duration) async -> Void)?
    ) {
        self.cli = cli
        self.pane = pane
        self.lines = lines
        self.revision = revision
        self.interval = interval
        self.sleep = sleep
        self.size = HerdrPaneSource.estimatedSize(lines)
    }

    func next() async -> PaneEvent? {
        while true {
            if closed { return nil }
            if let event = queued {
                queued = nil
                return event
            }
            if screenRequested {
                screenRequested = false
                return .screen(AnsiScreen.repaint(lines))
            }
            if let sleep { await sleep(interval) } else { try? await Task.sleep(for: interval) }
            if closed { return nil }
            if screenRequested { continue }
            let reply = await cli.read(pane)
            if closed { return nil }
            switch reply {
            case .screen(let text, let newRevision):
                failures = 0
                if let newRevision, newRevision == revision { continue }
                revision = newRevision
                let new = AnsiScreen.lines(from: text)
                guard let bytes = AnsiScreen.delta(from: lines, to: new) else { continue }
                lines = new
                let newSize = HerdrPaneSource.estimatedSize(new)
                if newSize != size {
                    size = newSize
                    queued = .size(cols: newSize.cols, rows: newSize.rows)
                }
                return .bytes(bytes)
            case .gone:
                closed = true
                return .exited
            case .failed:
                failures += 1
                if failures >= Self.maxFailures {
                    closed = true
                    return nil
                }
            }
        }
    }

    func requestScreen() {
        screenRequested = true
    }

    func close() {
        closed = true
    }
}

/// The panes of herdr, through its CLI.
///
/// herdr resizes a split (`pane resize --direction`), not a pane to a count of cells. So `resize` is always ignored.
/// The size of a pane is an estimate from its visible screen: the row count and the widest line.
/// This source never reads or writes a pane before a stream attaches to it, and it sends keys only for a `readWrite` stream.
public struct HerdrPaneSource: PaneSource {
    /// The time between two screen reads of one stream. Reason: 150 ms feels live, and one read costs one short process.
    public static let defaultPollInterval: Duration = .milliseconds(150)
    /// The smallest width that the source reports, in cells.
    static let minimumCols = 20

    private let cli: HerdrPaneCLI
    private let interval: Duration
    private let sleep: (@Sendable (Duration) async -> Void)?

    /// Creates the source.
    /// - Parameters:
    ///   - executable: the absolute path of the `herdr` binary.
    ///   - runner: runs the binary. A test gives a fake.
    ///   - environment: the environment of the daemon. The source passes only the names that `ProcessEnvironment` allows.
    ///   - pollInterval: the time between two screen reads.
    ///   - sleep: waits for the poll interval. A test gives a short wait. `nil` uses `Task.sleep`.
    public init(
        executable: String, runner: any ProcessRunner, environment: [String: String], pollInterval: Duration = defaultPollInterval,
        sleep: (@Sendable (Duration) async -> Void)? = nil
    ) {
        self.cli = HerdrPaneCLI(executable: executable, runner: runner, environment: environment)
        self.interval = pollInterval
        self.sleep = sleep
    }

    static func estimatedSize(_ lines: [String]) -> (cols: Int, rows: Int) {
        (max(minimumCols, lines.map(AnsiScreen.visibleWidth).max() ?? 0), max(1, lines.count))
    }

    public func attach(pane: PaneKey, cols: Int, rows: Int) async -> Result<PaneAttachment, PaneAttachFailure> {
        switch await cli.read(pane) {
        case .screen(let text, let revision):
            let lines = AnsiScreen.lines(from: text)
            let size = Self.estimatedSize(lines)
            let feed = HerdrPaneFeed(cli: cli, pane: pane, lines: lines, revision: revision, interval: interval, sleep: sleep)
            return .success(PaneAttachment(feed: feed, cols: size.cols, rows: size.rows))
        case .gone:
            return .failure(.notFound)
        case .failed(let reason):
            return .failure(.failed(reason))
        }
    }

    public func send(pane: PaneKey, inputs: [PaneInput]) async -> Bool {
        await cli.send(pane, inputs)
    }

    public func resize(pane: PaneKey, cols: Int, rows: Int) async -> PaneResizeOutcome {
        .ignored(note: "herdr resizes splits, not panes to a cell count")
    }
}

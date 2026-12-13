// The command and stream path of the app: one object that maps an agent to the client of its daemon,
// sends commands, and gives the terminal, prompt, timeline and diff views their sources.
import Foundation
import Observation
import OrchCore
import OrchTransport

/// The command part of the client of one daemon. A test of the diff pages gives a fake.
public nonisolated protocol FleetCommandSending: AnyObject, Sendable {
    /// Sends a command and returns its final outcome. It throws when nothing went out.
    func send(_ command: Command) async throws(CommandSendError) -> CommandOutcome
}

/// The client of one daemon, as the actions need it. `DaemonClient` is the real one.
public nonisolated protocol FleetCommandClient: FleetCommandSending {
    /// Opens a stream for a view.
    func openStream(_ request: StreamRequest) async -> ClientStream
}

extension DaemonClient: FleetCommandClient {}

/// The commands and the streams of the fleet.
///
/// Guarantees:
/// - Each command goes to the daemon that owns its agent. An agent of another daemon is never a target.
/// - Each call returns exactly one outcome. With no live link the outcome is `rejected` with `not_live`, and nothing goes out.
/// - It keeps one terminal model, one prompt model and one diff model for each agent, for at most `maxModels` agents,
///   so a tab change keeps the history, the draft and the scroll place.
/// - A closed inspector builds none of these models: a view asks for a model only when it shows.
@MainActor
@Observable
public final class FleetActions {
    @ObservationIgnored private let store: FleetStore
    @ObservationIgnored private let client: (DaemonID) -> (any FleetCommandClient)?
    @ObservationIgnored private var terminals: [AgentKey: TerminalPaneModel] = [:]
    @ObservationIgnored private var prompts: [AgentKey: PromptInputModel] = [:]
    @ObservationIgnored private var diffs: [AgentKey: DiffModel] = [:]
    @ObservationIgnored private var recent: [AgentKey] = []
    @ObservationIgnored private lazy var timeline = LinkTimelineSource(actions: self)
    /// The last result of a decision for each agent that failed. The attention box shows it. A new decision clears it.
    public private(set) var failures: [AgentKey: String] = [:]
    /// The agents with a decision on its way. The attention box turns its buttons off for them.
    public private(set) var pending: Set<AgentKey> = []

    /// The most agents with cached models. Reason: the inspector shows one agent; 16 covers a quick walk through a
    /// fleet, and a terminal model holds a screen buffer.
    static let maxModels = 16

    /// The code of an outcome that the app makes when the link is not live (PromptCommandSending).
    public nonisolated static let notLive = "not_live"

    /// Creates the actions.
    /// - Parameter client: the client of a daemon link, or `nil` when the link has no client.
    public init(store: FleetStore, client: @escaping (DaemonID) -> (any FleetCommandClient)?) {
        self.store = store
        self.client = client
    }

    /// The timeline source of the store.
    public var timelineSource: any TimelineSource { timeline }

    // MARK: - Commands

    /// Sends a command for an agent to its daemon and returns the outcome.
    public func send(_ action: String, to key: AgentKey, args: [String: JSONValue] = [:]) async -> CommandOutcome {
        let command = Command(action: action, target: EntityKey(kind: EntityKind.agent, id: key.id), args: args)
        return await send(command, daemonOf: key)
    }

    /// Sends a command to the daemon of an agent.
    public func send(_ command: Command, daemonOf key: AgentKey) async -> CommandOutcome {
        guard let agent = store.agent(key), let client = client(agent.daemon.id) else {
            return FleetActions.local(.rejected, code: FleetActions.notLive)
        }
        do {
            return try await client.send(command)
        } catch {
            switch error {
            case .notLive: return FleetActions.local(.rejected, code: FleetActions.notLive)
            case .full: return FleetActions.local(.rejected, code: "too_many_commands")
            case .invalid(let text): return FleetActions.local(.rejected, code: "invalid", reason: text)
            }
        }
    }

    /// An outcome that the app makes when nothing went out.
    nonisolated static func local(_ status: CommandStatus, code: String, reason: String? = nil) -> CommandOutcome {
        CommandOutcome(id: "", status: status, code: code, detail: reason.map { ["reason": .string($0)] })
    }

    /// The kinds of decision on an attention item.
    public enum Decision: Sendable, Equatable {
        /// `agent.approve`.
        case approve
        /// `agent.deny`.
        case deny
        /// `agent.answer` with one label for each question.
        case answer([String: String])
        /// `agent.interrupt`.
        case interrupt
        /// `agent.seen` with `not_stuck`.
        case notStuck

        fileprivate func matches(_ reason: AttentionReason) -> Bool {
            switch self {
            case .approve, .deny: return reason == .permission || reason == .plan
            case .answer: return reason == .question
            case .interrupt, .notStuck: return false
            }
        }
    }

    /// Permission decisions must carry the opaque identity captured at presentation.
    /// A missing or replaced request never falls back to the current request or a terminal.
    @discardableResult
    public func decide(_ decision: Decision, for key: AgentKey, item: String? = nil) async -> CommandOutcome {
        guard !pending.contains(key) else { return FleetActions.local(.rejected, code: "busy") }
        pending.insert(key)
        failures[key] = nil
        defer { pending.remove(key) }
        var args: [String: JSONValue] = [:]
        switch decision {
        case .approve, .deny, .answer:
            let code: String?
            if let agent = store.agent(key), agent.daemon.link.isLive {
                if let item, item == agent.decisionID, let record = agent.attention.first?.record,
                    let request = record.request?["request_id"]?.stringValue,
                    decision.matches(record.reason)
                {
                    args["request"] = .string(request)
                    code = nil
                } else {
                    code = "no_pending_request"
                }
            } else {
                code = FleetActions.notLive
            }
            if let code {
                let failure = FleetActions.local(.rejected, code: code)
                failures[key] = FleetActions.text(of: failure)
                return failure
            }
        case .interrupt, .notStuck: break
        }
        let action: String
        switch decision {
        case .approve: action = CommandAction.agentApprove
        case .deny: action = CommandAction.agentDeny
        case .answer(let answers):
            action = CommandAction.agentAnswer
            args["answers"] = .object(answers.mapValues { .string($0) })
        case .interrupt:
            action = CommandAction.agentInterrupt
            args = [:]
        case .notStuck:
            action = CommandAction.agentSeen
            args = ["not_stuck": true]
        }
        let outcome = await send(action, to: key, args: args)
        if outcome.status != .ok { failures[key] = FleetActions.text(of: outcome) }
        return outcome
    }

    /// One line for the user about an outcome that is not `ok`.
    public nonisolated static func text(of outcome: CommandOutcome) -> String {
        if let reason = outcome.detail?["reason"]?.stringValue, !reason.isEmpty {
            return Format.activity(reason, limit: 120)
        }
        switch outcome.code {
        case FleetActions.notLive?: return "The daemon is not connected."
        case "no_pending_request"?: return "The request is no longer open."
        case "no_control_path"?: return "The agent has no hook request and no herdr pane."
        case let code?: return "The daemon said \(Format.activity(code, limit: 40))."
        case nil: return outcome.status == .indeterminate ? "The result is not known." : "The command failed."
        }
    }

    // MARK: - Models for the inspector

    /// The terminal model of an agent. It opens its stream when its view has a size.
    public func terminal(for agent: AgentModel) -> TerminalPaneModel {
        touch(agent.key)
        if let model = terminals[agent.key] { return model }
        let model = TerminalPaneModel(
            target: EntityKey(kind: EntityKind.agent, id: agent.key.id),
            access: TerminalAccess.access(for: agent.record.capabilities),
            provider: LinkTerminalStreams(actions: self, key: agent.key))
        terminals[agent.key] = model
        return model
    }

    /// The prompt model of an agent.
    public func prompt(for agent: AgentModel) -> PromptInputModel {
        touch(agent.key)
        if let model = prompts[agent.key] { return model }
        let model = PromptInputModel(
            target: EntityKey(kind: EntityKind.agent, id: agent.key.id), sender: LinkPromptSender(actions: self, key: agent.key))
        prompts[agent.key] = model
        return model
    }

    /// The diff model of an agent.
    public func diff(for agent: AgentModel) -> DiffModel {
        touch(agent.key)
        if let model = diffs[agent.key] { return model }
        let model = DiffModel(source: WorktreeDiffSource(actions: self, key: agent.key))
        diffs[agent.key] = model
        return model
    }

    private func touch(_ key: AgentKey) {
        recent.removeAll { $0 == key }
        recent.append(key)
        while recent.count > FleetActions.maxModels {
            let old = recent.removeFirst()
            terminals.removeValue(forKey: old)?.stop()
            prompts[old] = nil
            diffs[old] = nil
        }
    }

    // MARK: - Links

    /// The client of the daemon of an agent, or `nil`.
    func client(of key: AgentKey) -> (any FleetCommandClient)? {
        guard let agent = store.agent(key) else { return nil }
        return client(agent.daemon.id)
    }

    /// The client and the worktree `id` of an agent, for `worktree.diff`.
    func diffTarget(of key: AgentKey) -> (client: any FleetCommandSending, worktree: String)? {
        guard let agent = store.agent(key), let worktree = agent.record.worktree, let client = client(agent.daemon.id) else {
            return nil
        }
        return (client, worktree)
    }
}

// MARK: - Prompt

/// Sends the commands of the prompt input of one agent.
final class LinkPromptSender: PromptCommandSending {
    private weak var actions: FleetActions?
    private let key: AgentKey

    init(actions: FleetActions, key: AgentKey) {
        self.actions = actions
        self.key = key
    }

    func send(_ command: Command) async -> CommandOutcome {
        guard let actions else { return FleetActions.local(.rejected, code: FleetActions.notLive) }
        return await actions.send(command, daemonOf: key)
    }
}

// MARK: - Terminal

/// Opens the `term` stream of one agent on the client of its daemon.
final class LinkTerminalStreams: TerminalStreamProviding {
    private weak var actions: FleetActions?
    private let key: AgentKey

    init(actions: FleetActions, key: AgentKey) {
        self.actions = actions
        self.key = key
    }

    func openTerminalStream(_ request: StreamRequest, onEvent: @escaping @MainActor (StreamEvent) -> Void) -> any TerminalStreamControlling {
        let control = LinkStreamControl()
        guard let client = actions?.client(of: key) else {
            Task { @MainActor in onEvent(.closed(.error)) }
            return control
        }
        control.start(client: client, request: request, onEvent: onEvent)
        return control
    }
}

/// The control of one client stream. Its operations run in order on one task, after the stream opened.
final class LinkStreamControl: TerminalStreamControlling {
    private enum Operation: Sendable {
        case consumed(Int)
        case input([UInt8])
        case resize(cols: Int, rows: Int)
    }

    private let operations: AsyncStream<Operation>
    private let sink: AsyncStream<Operation>.Continuation
    private var tasks: [Task<Void, Never>] = []
    private var isClosed = false
    /// The bytes of input that wait for the stream task. A view that floods input gets `false` above the limit.
    private var queuedInput = 0

    init() {
        (operations, sink) = AsyncStream.makeStream()
    }

    func start(client: any FleetCommandClient, request: StreamRequest, onEvent: @escaping @MainActor (StreamEvent) -> Void) {
        let operations = self.operations
        let opened = AsyncStream<ClientStream>.makeStream()
        tasks.append(
            Task.detached {
                let stream = await client.openStream(request)
                opened.continuation.yield(stream)
                opened.continuation.finish()
                for await event in stream.events {
                    await onEvent(event)
                }
            })
        tasks.append(
            Task.detached { [weak self] in
                var iterator = opened.stream.makeAsyncIterator()
                guard let stream = await iterator.next() else { return }
                for await operation in operations {
                    switch operation {
                    case .consumed(let bytes): await stream.consumed(bytes)
                    case .input(let bytes):
                        _ = await stream.sendInput(bytes)
                        await self?.inputSent(bytes.count)
                    case .resize(let cols, let rows): await stream.resize(cols: cols, rows: rows)
                    }
                }
                await stream.close()
            })
    }

    private func inputSent(_ count: Int) {
        queuedInput = max(0, queuedInput - count)
    }

    func consumed(_ bytes: Int) {
        guard !isClosed, bytes > 0 else { return }
        sink.yield(.consumed(bytes))
    }

    func sendInput(_ bytes: [UInt8]) -> Bool {
        guard !isClosed, !bytes.isEmpty, queuedInput + bytes.count <= Limits.standard.maxPendingInput else { return false }
        queuedInput += bytes.count
        sink.yield(.input(bytes))
        return true
    }

    func resize(cols: Int, rows: Int) {
        guard !isClosed else { return }
        sink.yield(.resize(cols: cols, rows: rows))
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        // The end of the operations closes the client stream. The event task ends with it.
        sink.finish()
        tasks.first?.cancel()
    }
}

// MARK: - Timeline

/// The `timeline` streams of the inspector, on the client of the daemon of each agent.
final class LinkTimelineSource: TimelineSource {
    private weak var actions: FleetActions?
    private var streams: [TimelineToken: Task<Void, Never>] = [:]
    private var next: UInt64 = 1

    init(actions: FleetActions) {
        self.actions = actions
    }

    func openTimeline(for key: AgentKey, into feed: TimelineFeed) -> TimelineToken {
        let token = TimelineToken(rawValue: next)
        next += 1
        guard let client = actions?.client(of: key) else { return token }
        let request = StreamRequest(kind: .timeline, target: EntityKey(kind: EntityKind.agent, id: key.id), cols: 0, rows: 0)
        streams[token] = Task.detached {
            let stream = await client.openStream(request)
            await withTaskCancellationHandler {
                for await event in stream.events {
                    switch event {
                    case .output(let bytes):
                        _ = feed.append(bytes: bytes)
                        await stream.consumed(bytes.count)
                    case .reset:
                        feed.reset()
                    default:
                        break
                    }
                }
            } onCancel: {
                Task { await stream.close() }
            }
        }
        return token
    }

    func closeTimeline(_ token: TimelineToken) {
        streams.removeValue(forKey: token)?.cancel()
    }
}

// MARK: - Diff

/// Loads the diff of the worktree of one agent with `worktree.diff`, page by page.
///
/// Guarantees: it joins the pages in order, it stops when the `etag` changes between two pages (the worktree changed),
/// and it asks for at most `maxPages` pages.
final class WorktreeDiffSource: DiffSource {
    private let target: @MainActor () -> (client: any FleetCommandSending, worktree: String)?

    /// The most pages of one diff. Reason: the daemon caps a diff at 2 MB in pages of about 512 KB, so 16 pages
    /// is far above a real diff and stops a peer that never says `more: false`.
    nonisolated static let maxPages = 16

    init(actions: FleetActions, key: AgentKey) {
        target = { [weak actions] in actions?.diffTarget(of: key) }
    }

    /// For tests: a fixed client and worktree.
    init(target: @escaping @MainActor () -> (client: any FleetCommandSending, worktree: String)?) {
        self.target = target
    }

    nonisolated func loadDiff(agentID: String) async throws -> DiffPayload {
        guard let (client, worktree) = await target() else { throw DiffLoadError.noWorktree }
        var text = ""
        var truncated = false
        var offset: Int64 = 0
        var etag: String?
        for _ in 0..<Self.maxPages {
            var args: [String: JSONValue] = [:]
            if offset > 0 { args["offset"] = .int(offset) }
            let command = Command(action: CommandAction.worktreeDiff, target: EntityKey(kind: EntityKind.worktree, id: worktree), args: args)
            let outcome: CommandOutcome
            do {
                outcome = try await client.send(command)
            } catch {
                throw DiffLoadError.notLive
            }
            guard outcome.status == .ok, let detail = outcome.detail else {
                throw DiffLoadError.daemon(FleetActions.text(of: outcome))
            }
            let pageTag = detail["etag"]?.stringValue
            if let etag, pageTag != etag { throw DiffLoadError.changed }
            etag = pageTag
            text += detail["diff"]?.stringValue ?? ""
            truncated = truncated || detail["truncated"]?.boolValue == true
            guard detail["more"]?.boolValue == true, let nextOffset = detail["next_offset"]?.intValue, nextOffset > offset else {
                return DiffPayload(text: text, isTruncated: truncated)
            }
            offset = nextOffset
        }
        return DiffPayload(text: text, isTruncated: true)
    }
}

/// Why a diff did not load. The text is for the user.
nonisolated enum DiffLoadError: Error, CustomStringConvertible {
    case noWorktree
    case notLive
    case changed
    case daemon(String)

    var description: String {
        switch self {
        case .noWorktree: return "The agent has no git worktree, or its daemon is not connected."
        case .notLive: return "The daemon is not connected."
        case .changed: return "The worktree changed during the load. Load it again."
        case .daemon(let text): return text
        }
    }
}

import Foundation
import OrchCore

/// One command, without the protocol envelope: who sent it, which action, for which entity, with which arguments.
public struct ControlCall: Sendable, Equatable {
    /// The client that sent the command.
    public var client: ClientInfo
    /// Who the daemon thinks the client is.
    public var peer: PeerInfo
    /// The entity that the action is for, or `nil`.
    public var target: EntityKey?
    /// The action name.
    public var action: String
    /// The arguments. They come from a peer and are untrusted.
    public var args: JSONValue

    /// Creates the value.
    public init(client: ClientInfo, peer: PeerInfo, target: EntityKey?, action: String, args: JSONValue = .object([:])) {
        self.client = client
        self.peer = peer
        self.target = target
        self.action = action
        self.args = args
    }
}

/// Reads the entities that a command needs. The daemon gives one that reads the store of the server.
public protocol EntityLookup: Sendable {
    /// The `agent` entity with this `id`, or `nil`.
    func agent(id: String) async -> AgentRecord?
    /// The `worktree` entity with this `id` (its path), or `nil`.
    func worktree(id: String) async -> WorktreeRecord?
}

/// Runs the commands of the app after `ServerHub` accepted them.
///
/// `ServerHub` and `CommandLedger` already did the checks of the protocol: the `epoch`, the age of 30 s, the dedup by the
/// client UUID, the precondition and the limit of running commands. A command reaches the router at most one time for
/// one `id`. The router runs the action and returns `CommandReply`: the hub sends `cmd.ack` first and `cmd.result` after it.
///
/// Guarantees:
/// - An action that the router does not know, or that it can not run for this agent, gets `rejected` with a code and a `reason`.
/// - A held `PermissionRequest` is the first path for approve, deny and answer. The herdr keys are the fallback, and only
///   for an agent in the state Needs you.
/// - Each control action writes one audit record, also a rejected one: who, when, agent, action, tool, input digest, result.
/// - Arguments from the client are untrusted: each one has a type check and a size limit.
/// - Output of git and herdr is untrusted: the router puts no text of them into a result, except the diff itself.
public final class CommandRouter: Sendable {
    /// A handler for an action that another part of the daemon owns, for example `agent.seen`.
    public typealias Handler = @Sendable (ControlCall) async -> CommandReply

    /// The longest `message` of a deny, in bytes. The hook reply cuts it too.
    static let maxMessageBytes = HookReply.maxMessageBytes
    /// The most answers in one `agent.answer`. Reason: the question tool of Claude Code asks at most 4 questions.
    static let maxAnswers = 16
    /// The longest question text or label in an answer, in bytes.
    static let maxAnswerBytes = 1_024
    /// The largest key index of a menu answer. Reason: a dialog has fewer than 10 options.
    static let maxOption = 9
    /// The time after a hook decision in which the keys path refuses, in milliseconds. Reason: one tick, one round trip and a double click.
    static let recentDecisionMs: Int64 = 5_000
    /// The raw size of one page of a diff, in bytes. Reason: a page must fit in one control frame after JSON escaping.
    static let diffPageBytes = 384 * 1_024
    /// The room that a `cmd.result` needs besides its diff text, in bytes. Reason: the envelope, the keys and the `id`.
    static let diffEnvelopeBytes = 4_096

    private let broker: PermissionBroker
    private let lookup: any EntityLookup
    private let herdr: (any HerdrControl)?
    private let terminator: Terminator
    private let diff: WorktreeDiff?
    private let audit: AuditLog?
    private let clock: any DaemonClock
    private let handlers: [String: Handler]
    private let maxControl: Int
    private let log: @Sendable (String) -> Void

    /// Creates the router.
    /// - Parameters:
    ///   - herdr: the fallback path. `nil` when herdr is not installed.
    ///   - diff: the maker of `worktree.diff`. `nil` turns the action off.
    ///   - handlers: the actions that another part owns. They run before the router looks at its own actions.
    ///   - maxControl: the control frame limit of the protocol. A diff page must fit in it.
    public init(
        broker: PermissionBroker, lookup: any EntityLookup, herdr: (any HerdrControl)?, processTable: any ProcessTable,
        signals: any ProcessSignaler, timer: any ControlTimer, diff: WorktreeDiff?, audit: AuditLog?, clock: any DaemonClock,
        handlers: [String: Handler] = [:], maxControl: Int = Limits.standard.maxControl,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.broker = broker
        self.lookup = lookup
        self.herdr = herdr
        self.terminator = Terminator(herdr: herdr, table: processTable, signals: signals, timer: timer)
        self.diff = diff
        self.audit = audit
        self.clock = clock
        self.handlers = handlers
        self.maxControl = maxControl
        self.log = log
    }

    /// Runs one command of the hub and returns its result.
    public func handle(_ request: ServerHub.CommandRequest) async -> CommandReply {
        await handle(
            ControlCall(client: request.client, peer: request.peer, target: request.target, action: request.action, args: request.args)
        )
    }

    /// Runs one call and returns its result. `handle(_:)` of the hub request calls it; a test calls it directly.
    public func handle(_ request: ControlCall) async -> CommandReply {
        if let handler = handlers[request.action] { return await handler(request) }
        switch request.action {
        case CommandAction.agentApprove: return await decide(request, .approve)
        case CommandAction.agentDeny: return await decide(request, .deny)
        case CommandAction.agentAnswer: return await decide(request, .answer)
        case CommandAction.agentPrompt: return await prompt(request)
        case CommandAction.agentInterrupt: return await interrupt(request)
        case CommandAction.agentTerminate: return await terminate(request)
        case CommandAction.worktreeDiff: return await worktreeDiff(request)
        case CommandAction.agentSeen, CommandAction.agentSnooze, CommandAction.agentMute:
            return Self.reject("unsupported", "this daemon has no handler for \(request.action)")
        default:
            return Self.reject(CommandCode.unknownAction, "the daemon does not know \(TextRules.singleLine(request.action, maxLength: 64))")
        }
    }

    // MARK: - Approve, deny, answer

    private enum Decision {
        case approve, deny, answer
    }

    private func decide(_ request: ControlCall, _ decision: Decision) async -> CommandReply {
        guard let agentID = Self.agentID(of: request) else { return Self.reject("bad_target", "the target must be an agent") }
        let args = UntrustedObject(request.args)
        let wanted = args?.text("request", maxLength: 64)
        let held: PermissionBroker.Request?
        if let wanted {
            held = broker.request(id: wanted).flatMap { $0.agentID == agentID ? $0 : nil }
            guard held != nil else { return finish(request, nil, .rejected(code: "no_pending_request", detail: Self.reason("that request is not open for this agent"))) }
        } else {
            held = broker.requests(agentID: agentID).first
        }

        if let held {
            let permission: PermissionDecision
            switch decision {
            case .approve:
                guard held.kind != .question else {
                    return finish(request, held, Self.reject(CommandCode.badArgs, "a question needs agent.answer"))
                }
                permission = .allow(updatedInput: nil)
            case .deny:
                var message = args?.text("message", maxLength: Self.maxMessageBytes) ?? "Denied from the orchestration app"
                if message.isEmpty { message = "Denied from the orchestration app" }
                permission = .deny(message: message, interrupt: args?.bool("interrupt") ?? false)
            case .answer:
                guard held.kind == .question else {
                    return finish(request, held, Self.reject(CommandCode.badArgs, "the open request is not a question"))
                }
                guard let answers = Self.answers(args) else {
                    return finish(request, held, Self.reject(CommandCode.badArgs, "answers must map a question to a label"))
                }
                permission = .allow(updatedInput: HookReply.answerInput(toolInput: held.toolInput, answers: answers))
            }
            switch broker.resolve(id: held.id, decision: permission) {
            case .delivered: return finish(request, held, .ok, path: "hook")
            case .unknown: return finish(request, held, .rejected(code: "no_pending_request", detail: Self.reason("the request ended before the decision")))
            }
        }
        return await keysFallback(request, agentID: agentID, decision: decision, args: args)
    }

    /// The path for an agent in a herdr pane when no hook request is held.
    private func keysFallback(_ request: ControlCall, agentID: String, decision: Decision, args: UntrustedObject?) async -> CommandReply {
        guard let record = await lookup.agent(id: agentID) else {
            return finish(request, nil, .rejected(code: CommandCode.unknownTarget, detail: Self.reason("no such agent")))
        }
        guard record.state == .needsInput else {
            return finish(request, nil, .rejected(code: "no_pending_request", detail: Self.reason("the agent does not wait for a decision")))
        }
        // A decision went out a moment ago, and the record is not yet up to date. A key press now would hit the next dialog.
        guard !broker.decidedRecently(agentID: agentID, withinMs: Self.recentDecisionMs) else {
            return finish(request, nil, .rejected(code: "no_pending_request", detail: Self.reason("a decision for this agent went out a moment ago")))
        }
        guard let herdr, let pane = PaneAddress(session: record.locator?.session, pane: record.locator?.pane) else {
            return finish(request, nil, .rejected(code: "no_control_path", detail: Self.reason("no hook request is held and the agent has no herdr pane")))
        }
        let keys: [String]
        switch decision {
        case .approve: keys = ["enter"]
        case .deny: keys = ["esc"]
        case .answer:
            guard let option = args?.integer("option", in: 0...Int64(Self.maxOption)) else {
                return finish(request, nil, Self.reject(CommandCode.badArgs, "the keys path needs an option from 0 to \(Self.maxOption)"))
            }
            keys = Array(repeating: "down", count: Int(option)) + ["enter"]
        }
        return finish(request, nil, Self.reply(await herdr.sendKeys(keys, to: pane)), path: "herdr")
    }

    // MARK: - Prompt, interrupt, terminate

    private func prompt(_ request: ControlCall) async -> CommandReply {
        guard let agentID = Self.agentID(of: request) else { return Self.reject("bad_target", "the target must be an agent") }
        guard case .string(let text)? = request.args.objectValue?["text"], !text.isEmpty,
            text.utf8.count <= HerdrCLI.maxPromptBytes, !text.utf8.contains(0)
        else { return Self.reject(CommandCode.badArgs, "text must be a text of 1 to \(HerdrCLI.maxPromptBytes) bytes") }
        let digest = AuditRecord.digest(of: text)
        guard let record = await lookup.agent(id: agentID) else {
            return finish(request, nil, .rejected(code: CommandCode.unknownTarget, detail: Self.reason("no such agent")), digest: digest)
        }
        guard let herdr, let pane = PaneAddress(session: record.locator?.session, pane: record.locator?.pane) else {
            return finish(request, nil, .rejected(code: "no_control_path", detail: Self.reason("the agent has no herdr pane")), digest: digest)
        }
        return finish(request, nil, Self.reply(await herdr.prompt(text, to: pane)), path: "herdr", digest: digest)
    }

    private func interrupt(_ request: ControlCall) async -> CommandReply {
        guard let agentID = Self.agentID(of: request) else { return Self.reject("bad_target", "the target must be an agent") }
        guard let record = await lookup.agent(id: agentID) else {
            return finish(request, nil, .rejected(code: CommandCode.unknownTarget, detail: Self.reason("no such agent")))
        }
        guard let herdr, let pane = PaneAddress(session: record.locator?.session, pane: record.locator?.pane) else {
            return finish(request, nil, .rejected(code: "no_control_path", detail: Self.reason("the agent has no herdr pane")))
        }
        return finish(request, nil, Self.reply(await herdr.sendKeys(["esc"], to: pane)), path: "herdr")
    }

    private func terminate(_ request: ControlCall) async -> CommandReply {
        guard let agentID = Self.agentID(of: request) else { return Self.reject("bad_target", "the target must be an agent") }
        guard let record = await lookup.agent(id: agentID) else {
            return finish(request, nil, .rejected(code: CommandCode.unknownTarget, detail: Self.reason("no such agent")))
        }
        let pid = record.pid.flatMap { Int32(exactly: $0) }
        let pane = PaneAddress(session: record.locator?.session, pane: record.locator?.pane)
        let result = await terminator.run(pid: pid, pane: pane)
        let how: String
        switch result {
        case .exited: how = "exit"
        case .terminated: how = "term"
        case .killed: how = "kill"
        case .exitSent: how = "exit_sent"
        case .notRunning:
            return finish(request, nil, .rejected(code: "not_running", detail: Self.reason("the process of the agent does not run")), path: "signal")
        case .noPath:
            return finish(request, nil, .rejected(code: "no_control_path", detail: Self.reason("the agent has no pid and no herdr pane")))
        case .failed(let text):
            return finish(request, nil, .failed(code: "terminate_failed", detail: Self.reason(text)), path: "signal")
        }
        return finish(request, nil, CommandReply(status: .ok, detail: ["how": .string(how)]), path: pane != nil && herdr != nil ? "herdr" : "signal")
    }

    // MARK: - Worktree diff

    private func worktreeDiff(_ request: ControlCall) async -> CommandReply {
        guard let diff else { return Self.reject("unsupported", "this daemon has no git") }
        guard let target = request.target, target.kind == EntityKind.worktree else {
            return Self.reject("bad_target", "the target must be a worktree")
        }
        let args = UntrustedObject(request.args)
        let offset = Int(args?.integer("offset", in: 0...Int64(WorktreeDiff.maxBytes)) ?? 0)
        var scope = WorktreeDiff.Scope.upstream
        if let text = args?.text("scope", maxLength: 16) {
            switch text {
            case "upstream": scope = .upstream
            case "head": scope = .head
            default: return Self.reject(CommandCode.badArgs, "scope must be upstream or head")
            }
        }
        guard await lookup.worktree(id: target.id) != nil else { return Self.reject(CommandCode.unknownTarget, "no such worktree") }
        switch await diff.diff(path: target.id, scope: scope) {
        case .failure(let fault):
            log("worktree.diff failed: \(fault)")
            return .failed(code: "git_failed", detail: Self.reason("git could not make the diff"))
        case .success(let result):
            return page(of: result, offset: offset)
        }
    }

    /// One page of a diff. The page ends at a line end and fits in one control frame, also after the JSON escaping.
    private func page(of result: WorktreeDiff.Result, offset: Int) -> CommandReply {
        let total = result.bytes.count
        let start = min(offset, total)
        let budget = maxControl - Self.diffEnvelopeBytes
        var end = min(total, start + Self.diffPageBytes)
        while true {
            let slice = WorktreeDiff.cut(Array(result.bytes[start..<end]), to: end - start)
            let pageEnd = start + slice.count
            let more = pageEnd < total
            var members: [String: JSONValue] = [
                "diff": .string(String(decoding: slice, as: UTF8.self)), "offset": .int(Int64(start)), "length": .int(Int64(slice.count)),
                "total": .int(Int64(total)), "more": .bool(more), "truncated": .bool(result.truncated), "base": .string(result.base),
                "etag": .string(result.etag),
            ]
            if more { members["next_offset"] = .int(Int64(pageEnd)) }
            let detail = JSONValue.object(members)
            if detail.encodedByteCount <= budget || end - start <= 1_024 { return CommandReply(status: .ok, detail: detail) }
            // The escaping made the page too large: take half of the raw bytes.
            end = start + (end - start) / 2
        }
    }

    // MARK: - Helpers

    private static func agentID(of request: ControlCall) -> String? {
        guard let target = request.target, target.kind == EntityKind.agent else { return nil }
        return target.id
    }

    private static func answers(_ args: UntrustedObject?) -> [String: String]? {
        guard let object = args?.members["answers"]?.objectValue, !object.isEmpty, object.count <= maxAnswers else { return nil }
        var result: [String: String] = [:]
        for (question, value) in object {
            guard case .string(let label) = value, question.utf8.count <= maxAnswerBytes, label.utf8.count <= maxAnswerBytes else { return nil }
            result[question] = label
        }
        return result
    }

    private static func reason(_ text: String) -> JSONValue {
        ["reason": .string(text)]
    }

    private static func reject(_ code: String, _ text: String) -> CommandReply {
        .rejected(code: code, detail: reason(text))
    }

    private static func reply(_ result: HerdrResult) -> CommandReply {
        switch result {
        case .done: return .ok
        case .failed(let text): return .failed(code: "herdr_failed", detail: reason(text))
        }
    }

    /// Writes the audit record of a control action and returns the reply.
    private func finish(
        _ request: ControlCall, _ held: PermissionBroker.Request?, _ reply: CommandReply, path: String? = nil,
        digest: String? = nil
    ) -> CommandReply {
        let peer = request.peer.node.isEmpty ? request.peer.via.wireValue : "\(request.peer.via.wireValue):\(request.peer.node)"
        let record = AuditRecord(
            atMs: clock.wallMs(), who: .init(client: request.client.name, instance: request.client.instance, peer: peer),
            target: request.target?.id, action: request.action, request: held?.id, tool: held?.toolName,
            inputDigest: digest ?? held.map { AuditRecord.digest(of: $0.toolInput) }, path: reply.status == .rejected ? nil : path,
            status: reply.status.wireValue, code: reply.code)
        if let audit, !audit.record(record) { log("audit: cannot write the record of \(request.action)") }
        return reply
    }
}

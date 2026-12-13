import OrchCore

/// The command handlers that the attention engine owns: `agent.seen`, `agent.snooze` and `agent.mute`.
///
/// Guarantees:
/// - Each handler checks that the target is an agent, and it reads each argument with a limit.
/// - Each handler changes the engine on its queue, then asks for a tick, so the app sees the effect at once.
/// - "Not Stuck" is `agent.seen` with `not_stuck: true`. It writes the feedback of the engine to the audit log.
enum AttentionCommands {
    /// The argument of `agent.seen` that turns it into "Not Stuck".
    static let notStuckKey = "not_stuck"

    /// The handlers for `CommandRouter(handlers:)`.
    static func handlers(
        box: EngineBox, audit: AuditLog?, clock: any DaemonClock, trigger: @escaping @Sendable () -> Void
    ) -> [String: CommandRouter.Handler] {
        [
            CommandAction.agentSeen: { call in
                guard let id = agentID(call) else { return badTarget }
                if UntrustedObject(call.args)?.bool(notStuckKey) == true {
                    let feedback = await box.read { $0.notStuck(agentID: id) }
                    guard let feedback else {
                        return .rejected(code: "no_suspect_item", detail: ["reason": "the agent has no suspect item"])
                    }
                    for entry in feedback { record(entry, call: call, audit: audit) }
                    trigger()
                    return .ok
                }
                box.markSeen(agentID: id)
                trigger()
                return .ok
            },
            CommandAction.agentSnooze: { call in
                guard let id = agentID(call) else { return badTarget }
                guard let text = UntrustedObject(call.args)?.text("span", maxLength: 32) else {
                    return .rejected(code: CommandCode.badArgs, detail: ["reason": "span must be 15m, 1h or until_change"])
                }
                let span = SnoozeSpan(wireValue: text)
                if case .unrecognized = span {
                    return .rejected(code: CommandCode.badArgs, detail: ["reason": "span must be 15m, 1h or until_change"])
                }
                guard await box.read({ $0.snooze(agentID: id, span: span) }) else {
                    return .rejected(code: "no_open_item", detail: ["reason": "the agent has no open attention item"])
                }
                trigger()
                return .ok
            },
            CommandAction.agentMute: { call in
                guard let id = agentID(call) else { return badTarget }
                guard let muted = UntrustedObject(call.args)?.bool("muted") else {
                    return .rejected(code: CommandCode.badArgs, detail: ["reason": "muted must be true or false"])
                }
                await box.read { $0.setMuted(agentID: id, muted) }
                trigger()
                return .ok
            },
        ]
    }

    private static let badTarget = CommandReply.rejected(code: "bad_target", detail: ["reason": "the target must be an agent"])

    private static func agentID(_ call: ControlCall) -> String? {
        guard let target = call.target, target.kind == EntityKind.agent, !target.id.isEmpty else { return nil }
        return target.id
    }

    /// One audit line for a "Not Stuck" feedback. The rule is the code. The evidence text stays out of the log.
    private static func record(_ feedback: AttentionFeedback, call: ControlCall, audit: AuditLog?) {
        let peer = call.peer.node.isEmpty ? call.peer.via.wireValue : "\(call.peer.via.wireValue):\(call.peer.node)"
        _ = audit?.record(
            AuditRecord(
                atMs: feedback.atMs, who: .init(client: call.client.name, instance: call.client.instance, peer: peer),
                target: feedback.agent, action: "attention.not_stuck", inputDigest: AuditRecord.digest(of: feedback.evidence),
                status: CommandStatus.ok.wireValue, code: feedback.rule))
    }
}

import OrchCore

/// Shows the held `PermissionRequest` hooks as agent facts: a session with an open request is in the state Needs you.
///
/// The adapter has the trust tier `hook`, the highest one, so its claim wins over the session file and the transcript.
/// It reports a session only while a request is open. When the decision goes out, the next tick shows the other sources again.
/// The adapter reads the `PermissionBroker`, which is safe from each thread.
public final class HookAdapter: AgentAdapter {
    /// The adapter name in the `machine` entity.
    public static let adapterName = "claude-hooks"

    private let broker: PermissionBroker
    private let startupFault: String?

    /// Creates the adapter.
    /// - Parameter startupFault: why the hook socket did not open, or `nil`. The adapter then reports `failed` in the machine entity.
    public init(broker: PermissionBroker, startupFault: String? = nil) {
        self.broker = broker
        self.startupFault = startupFault
    }

    public var name: String { Self.adapterName }

    public var capabilities: AdapterCapabilities {
        AdapterCapabilities(
            discover: .none, status: .none, blocked: .exact, toolCalls: .none, tokens: .none, timeline: .none, locator: .none,
            stability: .documented)
    }

    public func refresh() -> AdapterReport {
        var bySession: [String: [PermissionBroker.Request]] = [:]
        for request in broker.open { bySession[request.sessionID, default: []].append(request) }
        var observations: [AgentObservation] = []
        for session in bySession.keys.sorted() {
            guard let requests = bySession[session], let first = requests.first else { continue }
            observations.append(Self.observation(session: session, requests: requests, oldest: first))
        }
        if let startupFault {
            return AdapterReport(observations: observations, health: AdapterStatus(name: name, health: .down, detail: startupFault))
        }
        return AdapterReport(observations: observations, health: AdapterStatus(name: name, health: .ok))
    }

    private static func observation(session: String, requests: [PermissionBroker.Request], oldest: PermissionBroker.Request)
        -> AgentObservation
    {
        let substate: AgentSubstate
        var capabilities: [Capability] = [.approve]
        switch oldest.kind {
        case .permission: substate = .permission
        case .question:
            substate = .question
            capabilities.append(.answer)
        case .plan: substate = .plan
        }
        let facts = AgentFacts(
            title: oldest.cwd.map(TextRules.lastPathComponent), harness: "claude-code", cwd: oldest.cwd,
            activity: "wants to use \(TextRules.singleLine(oldest.toolName, maxLength: 64))", capabilities: capabilities,
            lastEventMs: oldest.openedWallMs)
        let claim = StateClaim(
            state: .needsInput, substate: substate, confidence: .high, evidence: "PermissionRequest hook is open", tier: .hook,
            sinceMs: oldest.openedWallMs)
        return AgentObservation(
            ref: AgentRef(adapter: adapterName, nativeID: session, sessionID: session, pids: [], pidsKnown: false, cwd: oldest.cwd, agent: "claude"),
            entityID: oldest.agentID, identity: .firstParty, facts: facts, claim: claim)
    }
}

import OrchCore

public nonisolated enum BriefingWindow: String, CaseIterable, Sendable, Equatable {
    case sinceAway = "Since away"
    case minutes15 = "15m"
    case hour1 = "1h"
    case hours4 = "4h"
    case all = "All"
}

public nonisolated struct BriefingItem: Identifiable, Sendable, Equatable {
    public var id: String
    public var agentKey: AgentKey?
    public var title: String
    public var deviceName: String
    public var provider: String
    public var detail: String
    public var ageMs: Int64?
    public var badgeTone: StateStyle.Hue
}

public struct CatchUpBriefing {
    public var sinceMs: Int64?
    public var liveSessionCount: Int
    public var liveDeviceCount: Int
    public var projectCount: Int
    public var needsYou: [BriefingItem] = []
    public var finished: [BriefingItem] = []
    public var stillWorking: [BriefingItem] = []
    public var watch: [BriefingItem] = []
    public var offlineDevices: [DaemonModel]
    public var recentEvents: [ChangeEvent]

    public static func build(store: FleetStore, window: BriefingWindow) -> CatchUpBriefing {
        let now = store.clock.nowMs
        let cutoff: Int64? = switch window {
        case .sinceAway: store.awaySinceMs ?? (now - 3_600_000)
        case .minutes15: now - 900_000
        case .hour1: now - 3_600_000
        case .hours4: now - 14_400_000
        case .all: nil
        }
        let live = store.agents.filter { $0.daemon.link.isLive }
        let devices = store.fleetDevices
        let projects = Set(live.compactMap { $0.worktree?.repoRoot ?? $0.record.cwd }.filter { !$0.isEmpty })
        let events = store.changeHistory.events(sinceMs: cutoff)
        let history = Dictionary(grouping: store.changeHistory.events, by: \.agentKey)
        var result = CatchUpBriefing(sinceMs: cutoff, liveSessionCount: live.count,
            liveDeviceCount: devices.count { $0.link.isLive }, projectCount: projects.count,
            offlineDevices: devices.filter { !$0.link.isLive }, recentEvents: events)

        func rank(_ agent: AgentModel) -> (Int, Int64, AgentKey) {
            let record = agent.record
            return (FleetSort.tier(state: record.state, confidence: record.confidence), record.sinceMs ?? .max, agent.key)
        }
        for agent in live.sorted(by: { rank($0) < rank($1) }) {
            let record = agent.record
            let style = StateStyle(record.state)
            func item(_ detail: String, tone: StateStyle.Hue, at: Int64? = nil) -> BriefingItem {
                BriefingItem(id: agent.key.description, agentKey: agent.key, title: agent.title,
                    deviceName: agent.daemon.name, provider: agent.digest.harness.name, detail: detail,
                    ageMs: (at ?? record.sinceMs).map { max(0, now &- $0) }, badgeTone: tone)
            }
            if style.isSalient {
                result.needsYou.append(item(agent.digest.stateLabel, tone: style.hue))
            }
            let changes = history[agent.key] ?? []
            let completion = changes.filter {
                $0.kind == .checkPassed || ($0.kind == .stateTransition && ($0.after == .ready || $0.after == .ended))
            }.map(\.atMs).max()
            if record.state != .working && !style.isSalient, let completion, completion >= (cutoff ?? .min) {
                let passed = currentCheckPassed(record, changes: changes)
                let detail = record.state == .ended ? "Session ended"
                    : (passed ? "Checks passed" : "Turn finished — verify checks")
                result.finished.append(item(detail, tone: passed ? .ready : .idle, at: completion))
            }
            if record.state == .working {
                result.stillWorking.append(item(agent.digest.step ?? agent.digest.activity ?? "Working", tone: .working))
            }
            var warnings: [String] = []
            if let context = record.progress?.context, let fraction = context.fraction,
               context.pressure == .high || context.pressure == .critical {
                warnings.append("Context at \(Int((fraction * 100).rounded()))%")
            }
            if let collision = agent.collision, collision.severity == .overlappingFiles || collision.severity == .sharedWorkspace {
                warnings.append(collision.shortLabel)
            }
            if !warnings.isEmpty {
                result.watch.append(item(warnings.joined(separator: " · "), tone: .needs))
            }
        }
        return result
    }

    private static func currentCheckPassed(_ record: AgentRecord, changes: [ChangeEvent]) -> Bool {
        guard let check = record.progress?.check, check.status == .passed else { return false }
        let prompt = record.progress?.milestones?.filter { $0.kind == .prompt }.compactMap(\.atMs).max()
        let working = changes.last { $0.kind == .stateTransition && $0.after == .working }?.atMs
        let start = [record.turnStartedMs, prompt, working].compactMap { $0 }.max()
        // A newly received report can still describe an old check. Prefer its actual timestamp.
        if let time = check.atMs, let start { return time >= start }
        guard let observed = changes.last(where: { $0.kind == .checkPassed || $0.kind == .checkFailed }),
              observed.kind == .checkPassed else { return false }
        return observed.atMs >= (start ?? .min)
    }
}

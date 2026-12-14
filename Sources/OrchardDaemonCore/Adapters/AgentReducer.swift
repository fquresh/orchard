import OrchCore

/// The result of one reducer run.
public struct ReducerOutput: Sendable, Equatable {
    /// Each `agent` entity that exists now, by `id`. The `worktree` field is empty: the git stage sets it.
    public var agents: [String: AgentRecord]
    /// The time at which a timer rule can change a state with no new observation, or `nil`.
    public var wakeAt: Instant?
    /// The `id` of each group that the reducer dropped, because an earlier group had the same `id`.
    /// It is empty in normal work. The engine logs it and shows it in the health of the `machine` entity.
    public var conflicts: [String] = []
    /// The count of times that the reducer dropped, because they were outside the plausible window.
    public var droppedTimes = 0
    /// CPU counters stay local to the daemon.
    public var cpuMsByAgent: [String: Int64] = [:]
}

/// Merges the observations of each adapter into `agent` entities.
///
/// Guarantees:
/// - Observations of different adapters join by session ID, then by pid, then by pane.
///   A locator with unknown processes joins by `cwd` only when the match is the only one.
/// - A claim with a confidence above `low` wins against a claim with the confidence `low`.
///   Then the claim with the best trust level wins. On the same level, the state with the higher rank wins.
/// - A claim of `unknown` gives way to a claim that knows more.
/// - A source that cannot prove idle never gives `idle`: the state is `unknown`.
/// - Each state has a confidence and one evidence line.
/// - The same input gives the same output: the order of the observations does not matter.
/// - A time outside 2001 to 2100 (a damaged file, a unit fault) is dropped at the input, so no time math can trap.
public struct AgentReducer {
    /// How long a state from a multiplexer or from terminal text must stay before it replaces another state.
    ///
    public static let multiplexerHoldMs: Int64 = 2_000

    /// The age of a turn end at which `ready` becomes `idle.dormant`.
    ///
    public static let dormantAfterMs: Int64 = 24 * 3_600_000

    /// The state that the daemon shows for one agent, and a state that waits for the hold time.
    private struct Track {
        var state: AgentState
        var substate: AgentSubstate?
        var confidence: Confidence
        var evidence: String
        var sinceMs: Int64?
        var pending: Pending?
    }

    private struct Pending {
        var state: AgentState
        var substate: AgentSubstate?
        var since: Instant
    }

    private var tracks: [String: Track] = [:]
    private var seenAtMs: [String: Int64] = [:]

    /// Creates a reducer with no memory.
    public init() {}

    /// Records that the user saw the agent at a wall time. A later turn end clears the effect.
    /// The memory lives as long as the agent exists in the output, and it does not survive a daemon restart.
    public mutating func markSeen(agentID: String, atMs: Int64) {
        guard TextRules.plausibleTimeMs.contains(atMs) else { return }
        seenAtMs[agentID] = max(seenAtMs[agentID] ?? atMs, atMs)
    }

    /// Merges the observations of one moment.
    /// `now` drives the hold timer. `wallMs` drives the 24 h rule and the fallback of `since`.
    public mutating func reduce(_ observations: [AgentObservation], now: Instant, wallMs: Int64) -> ReducerOutput {
        var agents: [String: AgentRecord] = [:]
        var cpuMsByAgent: [String: Int64] = [:]
        var wake: Instant?
        var conflicts: [String] = []
        var droppedTimes = 0
        let observations = observations.map { Self.sanitize($0, dropped: &droppedTimes) }
        // The wall time comes from the clock of the daemon. The clamp keeps the math safe also for a broken clock.
        let wallMs = min(max(wallMs, TextRules.plausibleTimeMs.lowerBound), TextRules.plausibleTimeMs.upperBound)
        func wakeBy(_ time: Instant) {
            wake = min(wake ?? time, time)
        }

        for members in Self.join(observations) {
            guard let id = Self.entityID(of: members) else { continue }
            guard agents[id] == nil else {
                // Two groups with one `id`: an adapter reported the same agent twice. The first group stays.
                conflicts.append(id)
                continue
            }
            let facts = Self.mergeFacts(members)
            cpuMsByAgent[id] = facts.cpuMs
            let seenAt = seenAtMs[id]
            let picked = Self.pickClaim(members)
            let claim = Self.applyIdleRules(picked, turnEndedMs: facts.turnEndedMs, seenAtMs: seenAt, wallMs: wallMs)
            if claim.state == .ready, claim.tier.canProveIdle, let end = facts.turnEndedMs ?? claim.sinceMs {
                let remaining = end + Self.dormantAfterMs - wallMs
                if remaining > 0 { wakeBy(now + remaining) }
            }

            var track: Track
            if var known = tracks[id] {
                let sameState = known.state == claim.state && known.substate == claim.substate
                let applyAtOnce = !claim.tier.needsHold || claim.state == .needsInput || claim.state == .failed
                if sameState {
                    known.pending = nil
                    known.confidence = claim.confidence
                    known.evidence = claim.evidence
                    if known.sinceMs == nil { known.sinceMs = claim.sinceMs }
                } else if applyAtOnce {
                    Self.apply(claim, to: &known, wallMs: wallMs)
                } else if let pending = known.pending, pending.state == claim.state, pending.substate == claim.substate {
                    if now - pending.since >= Self.multiplexerHoldMs {
                        Self.apply(claim, to: &known, wallMs: wallMs)
                    } else {
                        wakeBy(pending.since + Self.multiplexerHoldMs)
                    }
                } else {
                    known.pending = Pending(state: claim.state, substate: claim.substate, since: now)
                    wakeBy(now + Self.multiplexerHoldMs)
                }
                track = known
            } else {
                // The first sight of an agent has no older state to protect, so the state applies at once.
                track = Track(
                    state: claim.state, substate: claim.substate, confidence: claim.confidence, evidence: claim.evidence,
                    sinceMs: claim.sinceMs ?? wallMs, pending: nil)
            }
            tracks[id] = track

            let seen = seenAt.map { seenTime in facts.turnEndedMs.map { seenTime >= $0 } ?? true } ?? false
            var capabilities = Capability.knownCases.filter { facts.capabilities.contains($0) }
            if facts.entrypoint == .desktop {
                capabilities = capabilities.filter { Capability.desktopAllowed.contains($0) }
            }
            agents[id] = AgentRecord(
                title: facts.title ?? "", harness: facts.harness ?? "", harnessVersion: facts.harnessVersion,
                entrypoint: facts.entrypoint, model: facts.model, effort: facts.effort, cwd: facts.cwd, worktree: nil,
                state: track.state, substate: track.substate, confidence: track.confidence, evidence: track.evidence,
                sinceMs: track.sinceMs, activity: facts.activity, turnStartedMs: facts.turnStartedMs, tokens: facts.tokens,
                costUSD: nil, pid: facts.pid.map(Int64.init), locator: facts.locator, capabilities: capabilities,
                flags: AgentFlags(seen: seen), lastEventMs: facts.lastEventMs, progress: facts.progress)
        }

        tracks = tracks.filter { agents[$0.key] != nil }
        seenAtMs = seenAtMs.filter { agents[$0.key] != nil }
        return ReducerOutput(agents: agents, wakeAt: wake, conflicts: conflicts.sorted(), droppedTimes: droppedTimes, cpuMsByAgent: cpuMsByAgent)
    }

    /// Drops each time of an observation that is outside the plausible window, and counts it.
    static func sanitize(_ observation: AgentObservation, dropped: inout Int) -> AgentObservation {
        func clean(_ value: Int64?) -> Int64? {
            guard let value else { return nil }
            guard TextRules.plausibleTimeMs.contains(value) else {
                dropped += 1
                return nil
            }
            return value
        }
        var result = observation
        result.claim.sinceMs = clean(observation.claim.sinceMs)
        result.facts.turnStartedMs = clean(observation.facts.turnStartedMs)
        result.facts.turnEndedMs = clean(observation.facts.turnEndedMs)
        result.facts.lastEventMs = clean(observation.facts.lastEventMs)
        return result
    }

    private static func apply(_ claim: StateClaim, to track: inout Track, wallMs: Int64) {
        // `since` belongs to the state. A change of the substate alone keeps it.
        if track.state != claim.state { track.sinceMs = claim.sinceMs ?? wallMs }
        track.state = claim.state
        track.substate = claim.substate
        track.confidence = claim.confidence
        track.evidence = claim.evidence
        track.pending = nil
    }

    // MARK: - The state

    /// Picks the claim that gives the state.
    /// The order is: a claim with a confidence above `low`, then the best trust level, then the higher rank.
    /// Reason for the first key: a weak guess of a better source must not hide a clear signal of another source.
    /// For example, a transcript with an open tool call must not hide a dialog that herdr sees.
    /// A claim of `unknown` gives way to the best claim that knows more.
    static func pickClaim(_ members: [AgentObservation]) -> StateClaim {
        let sorted = members.map(\.claim).sorted { a, b in
            let weakA = a.confidence == .low || a.state == .unknown
            let weakB = b.confidence == .low || b.state == .unknown
            if weakA != weakB { return !weakA }
            if a.tier != b.tier { return a.tier > b.tier }
            if a.state.rank != b.state.rank { return a.state.rank < b.state.rank }
            return a.evidence < b.evidence
        }
        guard let top = sorted.first else { return .unknown("no source reports this agent", tier: .screenText) }
        if top.state == .unknown {
            let better = sorted.first { $0.state != .unknown && !($0.state == .idle && !$0.tier.canProveIdle) }
            if let better { return better }
        }
        return top
    }

    /// Applies the idle guard, the seen flag and the 24 h rule to one claim.
    static func applyIdleRules(_ claim: StateClaim, turnEndedMs: Int64?, seenAtMs: Int64?, wallMs: Int64) -> StateClaim {
        var result = claim
        if claim.state == .idle && !claim.tier.canProveIdle {
            // The worst defect is a wrong Idle. A source of screen patterns reports idle when it knows nothing.
            return StateClaim(
                state: .unknown, confidence: .low, evidence: claim.evidence + "; this source cannot prove idle",
                tier: claim.tier, sinceMs: claim.sinceMs)
        }
        guard claim.state == .ready, claim.tier.canProveIdle else { return result }
        let end = turnEndedMs ?? claim.sinceMs
        if let end, wallMs - end >= dormantAfterMs {
            result.state = .idle
            result.substate = .dormant
            result.evidence += "; the turn ended 24 h ago or more"
            result.sinceMs = end + dormantAfterMs
        } else if let seenAtMs, seenAtMs >= (end ?? Int64.min) {
            result.state = .idle
            result.substate = .recent
            result.evidence += "; the user saw the result"
            result.sinceMs = seenAtMs
        }
        return result
    }

    // MARK: - The fields

    /// The `id` of the entity of one group: the strongest identity, then the smallest `id`.
    static func entityID(of members: [AgentObservation]) -> String? {
        members.max { a, b in
            if a.identity != b.identity { return a.identity < b.identity }
            return a.entityID > b.entityID
        }?.entityID
    }

    /// Merges the fields of one group. For each field, the first source that knows it wins.
    /// The order of the sources is: the strongest identity, then the best trust level, then the adapter name.
    static func mergeFacts(_ members: [AgentObservation]) -> AgentFacts {
        let ordered = members.sorted { a, b in
            if a.identity != b.identity { return a.identity > b.identity }
            if a.claim.tier != b.claim.tier { return a.claim.tier > b.claim.tier }
            return a.ref.adapter < b.ref.adapter
        }
        var merged = AgentFacts()
        for member in ordered {
            let facts = member.facts
            merged.title = merged.title ?? facts.title
            merged.harness = merged.harness ?? facts.harness
            merged.harnessVersion = merged.harnessVersion ?? facts.harnessVersion
            merged.entrypoint = merged.entrypoint ?? facts.entrypoint
            merged.model = merged.model ?? facts.model
            merged.effort = merged.effort ?? facts.effort
            merged.cwd = merged.cwd ?? facts.cwd
            merged.activity = merged.activity ?? facts.activity
            merged.turnStartedMs = merged.turnStartedMs ?? facts.turnStartedMs
            merged.turnEndedMs = merged.turnEndedMs ?? facts.turnEndedMs
            merged.tokens = merged.tokens ?? facts.tokens
            merged.pid = merged.pid ?? facts.pid
            if let cpu = facts.cpuMs, cpu >= 0 { merged.cpuMs = max(merged.cpuMs ?? 0, cpu) }
            merged.locator = merged.locator ?? facts.locator
            merged.lastEventMs = merged.lastEventMs ?? facts.lastEventMs
            merged.progress = merged.progress ?? facts.progress
            for capability in facts.capabilities where !merged.capabilities.contains(capability) {
                merged.capabilities.append(capability)
            }
        }
        return merged
    }

    // MARK: - The join

    /// Groups the observations that describe the same agent. Each group has at most one observation of one adapter.
    static func join(_ observations: [AgentObservation]) -> [[AgentObservation]] {
        let sorted = observations.sorted { a, b in
            if a.ref.adapter != b.ref.adapter { return a.ref.adapter < b.ref.adapter }
            if a.ref.nativeID != b.ref.nativeID { return a.ref.nativeID < b.ref.nativeID }
            return a.entityID < b.entityID
        }
        var sets = JoinSets(adapters: sorted.map(\.ref.adapter))

        var bySession: [String: [Int]] = [:]
        var byPid: [Int32: [Int]] = [:]
        var byPane: [PaneKey: [Int]] = [:]
        for (index, observation) in sorted.enumerated() {
            if let session = observation.ref.sessionID, !session.isEmpty { bySession[session, default: []].append(index) }
            for pid in Set(observation.ref.pids) where pid > 0 { byPid[pid, default: []].append(index) }
            if let pane = observation.ref.pane { byPane[pane, default: []].append(index) }
        }
        // The order of the passes is the order of the keys: session ID, then pid, then pane.
        for key in bySession.keys.sorted() { sets.uniteAll(bySession[key] ?? []) }
        for key in byPid.keys.sorted() { sets.uniteAll(byPid[key] ?? []) }
        for key in byPane.keys.sorted(by: { ($0.session, $0.pane) < ($1.session, $1.pane) }) { sets.uniteAll(byPane[key] ?? []) }

        // The last key is `cwd`. It is weak, so it applies only to a locator that could not read the processes,
        // and only when one locator and one first-party agent share the folder.
        var firstPartyRoots: Set<Int> = []
        for index in sorted.indices where sorted[index].identity == .firstParty { firstPartyRoots.insert(sets.find(index)) }
        var locatorsByCwd: [String: [Int]] = [:]
        var ownersByCwd: [String: Set<Int>] = [:]
        for (index, observation) in sorted.enumerated() {
            guard let cwd = observation.ref.cwd, !cwd.isEmpty else { continue }
            let root = sets.find(index)
            if firstPartyRoots.contains(root) {
                if observation.identity == .firstParty { ownersByCwd[cwd, default: []].insert(index) }
            } else if observation.identity == .derived && !observation.ref.pidsKnown {
                locatorsByCwd[cwd, default: []].append(index)
            }
        }
        for cwd in locatorsByCwd.keys.sorted() {
            guard let locators = locatorsByCwd[cwd], locators.count == 1, let locator = locators.first,
                let owners = ownersByCwd[cwd], owners.count == 1, let owner = owners.first
            else { continue }
            let a = sorted[locator].ref.agent
            let b = sorted[owner].ref.agent
            if let a, let b, a != b { continue }
            sets.unite(locator, owner)
        }

        var groups: [Int: [AgentObservation]] = [:]
        var order: [Int] = []
        for (index, observation) in sorted.enumerated() {
            let root = sets.find(index)
            if groups[root] == nil { order.append(root) }
            groups[root, default: []].append(observation)
        }
        return order.compactMap { groups[$0] }
    }
}

/// Disjoint sets of observations. A union that puts two observations of one adapter into one set is refused.
private struct JoinSets {
    private var parent: [Int]
    private var adapters: [Set<String>]

    init(adapters names: [String]) {
        parent = Array(names.indices)
        adapters = names.map { [$0] }
    }

    mutating func find(_ index: Int) -> Int {
        var root = index
        while parent[root] != root { root = parent[root] }
        var cursor = index
        while parent[cursor] != root {
            let next = parent[cursor]
            parent[cursor] = root
            cursor = next
        }
        return root
    }

    mutating func unite(_ a: Int, _ b: Int) {
        let rootA = find(a)
        let rootB = find(b)
        guard rootA != rootB, adapters[rootA].isDisjoint(with: adapters[rootB]) else { return }
        let keep = min(rootA, rootB)
        let drop = max(rootA, rootB)
        parent[drop] = keep
        adapters[keep].formUnion(adapters[drop])
    }

    mutating func uniteAll(_ indices: [Int]) {
        guard let first = indices.first else { return }
        for other in indices.dropFirst() { unite(first, other) }
    }
}

// The derived values of the fleet as pure functions: the rank sort, the 4 sections, the counts, the groups, the filters.
// No function here reads a clock or a view. The store calls `FleetLayout.make` after each batch.
import Foundation
import OrchCore

/// The fields of one agent that the layout needs. A value type, so the layout is a pure function.
public nonisolated struct AgentSummary: Sendable, Equatable {
    /// The key of the agent.
    public var key: AgentKey
    /// The title of the session.
    public var title: String
    /// The state.
    public var state: AgentState
    /// The substate.
    public var substate: AgentSubstate?
    /// How sure the daemon is about the state.
    public var confidence: Confidence
    /// The time at which the state started, in ms since the Unix epoch.
    public var sinceMs: Int64?
    /// The harness, for example `claude-code`.
    public var harness: String
    /// The model name.
    public var model: String?
    /// The activity line.
    public var activity: String?
    /// The display name of the device.
    public var device: String
    /// The link of the device. The device groups and the device scope use it, because 2 devices can have one name.
    public var deviceID: DaemonID
    /// `true` when the link of the device is not live, so the state is old.
    public var isStale: Bool
    /// The name of the repo, or `nil` for an agent with no worktree.
    public var repo: String?
    /// The branch, or `nil`.
    public var branch: String?
    /// The size of the context in tokens.
    public var contextTokens: Int64
    /// The step that runs now. The text filter reads it.
    public var step: String?
    /// The last folder of the working directory. The text filter reads it.
    public var folder: String?

    /// Creates a summary.
    public init(
        key: AgentKey, title: String = "", state: AgentState = .unknown, substate: AgentSubstate? = nil,
        confidence: Confidence = .low, sinceMs: Int64? = nil, harness: String = "", model: String? = nil,
        activity: String? = nil, device: String = "", deviceID: DaemonID? = nil, isStale: Bool = false, repo: String? = nil,
        branch: String? = nil, contextTokens: Int64 = 0, step: String? = nil, folder: String? = nil
    ) {
        self.step = step
        self.folder = folder
        self.deviceID = deviceID ?? DaemonID(device)
        self.isStale = isStale
        self.key = key
        self.title = title
        self.state = state
        self.substate = substate
        self.confidence = confidence
        self.sinceMs = sinceMs
        self.harness = harness
        self.model = model
        self.activity = activity
        self.device = device
        self.repo = repo
        self.branch = branch
        self.contextTokens = contextTokens
    }
}

extension AgentSummary {
    /// `true` when each field that the layout reads with no text filter is equal: the sort, the section,
    /// the counts and the groups. The texts and the context size do not count.
    public func hasSameLayout(as other: AgentSummary) -> Bool {
        key == other.key && state == other.state && substate == other.substate && confidence == other.confidence
            && sinceMs == other.sinceMs && harness == other.harness && device == other.device && deviceID == other.deviceID
            && isStale == other.isStale && repo == other.repo && branch == other.branch
    }
}

/// The 4 sections of the fleet content, in display order.
public nonisolated enum FleetSection: Int, Sendable, CaseIterable, Comparable {
    /// Agents that wait for the user, failed, or look suspect.
    case needsAttention
    /// Agents that work, and agents whose result the user did not see.
    case active
    /// Agents that went idle less than 24 h ago.
    case idleToday
    /// Agents that are idle for 24 h or more, ended, or have no trusted state.
    case dormant

    public static func < (lhs: FleetSection, rhs: FleetSection) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The title of the section, in title case.
    public var title: String {
        switch self {
        case .needsAttention: return "Needs Attention"
        case .active: return "Active"
        case .idleToday: return "Idle Today"
        case .dormant: return "Dormant"
        }
    }

    /// The age after which an idle agent with no substate counts as dormant.
    public static let dormantAfterMs: Int64 = 24 * 3_600 * 1_000

    /// The section of an agent.
    ///
    /// - `needs_input` and `failed` need attention. `suspect` needs attention, except with low confidence.
    /// - `working`, `ready` and a low-confidence `suspect` are active.
    /// - `idle` is "Idle Today" or "Dormant" by its substate. With no usable substate, the age decides.
    /// - `unknown`, `ended` and a state that this build does not know are dormant.
    public static func of(state: AgentState, substate: AgentSubstate?, confidence: Confidence, sinceMs: Int64?, nowMs: Int64)
        -> FleetSection
    {
        switch state {
        case .needsInput, .failed:
            return .needsAttention
        case .suspect:
            return confidence == .low ? .active : .needsAttention
        case .working, .ready:
            return .active
        case .idle:
            if substate == .dormant { return .dormant }
            if substate == .recent { return .idleToday }
            if let sinceMs, nowMs - sinceMs >= dormantAfterMs { return .dormant }
            return .idleToday
        case .unknown, .ended, .unrecognized:
            return .dormant
        }
    }
}

/// The rank sort of the fleet.
public nonisolated enum FleetSort {
    /// The tier of an agent in "Needs Attention": 1 for a request, 2 for a failure or a high-confidence suspect, 3 for the rest.
    public static func tier(state: AgentState, confidence: Confidence) -> Int {
        switch state {
        case .needsInput: return 1
        case .failed: return 2
        case .suspect: return confidence == .high ? 2 : 3
        default: return 3
        }
    }

    /// `true` when `lhs` shows before `rhs` in the same section.
    ///
    /// "Needs Attention" sorts by tier, then the longest wait first. "Active" sorts by state rank, then the oldest
    /// state first. So a new item goes to the end of its group and the rows above it do not move.
    /// "Idle Today" and "Dormant" sort by state rank, then the newest state first.
    /// The key of the agent is the last tie-break, so the order is total and stable.
    public static func precedes(_ lhs: AgentSummary, _ rhs: AgentSummary, in section: FleetSection) -> Bool {
        let leftGroup: Int, rightGroup: Int
        if section == .needsAttention {
            leftGroup = tier(state: lhs.state, confidence: lhs.confidence)
            rightGroup = tier(state: rhs.state, confidence: rhs.confidence)
        } else {
            leftGroup = lhs.state.rank
            rightGroup = rhs.state.rank
        }
        if leftGroup != rightGroup { return leftGroup < rightGroup }
        if section == .needsAttention, lhs.state.rank != rhs.state.rank { return lhs.state.rank < rhs.state.rank }
        if lhs.sinceMs != rhs.sinceMs {
            // An agent with no start time goes last in each section.
            guard let left = lhs.sinceMs else { return false }
            guard let right = rhs.sinceMs else { return true }
            let oldestFirst = section == .needsAttention || section == .active
            return oldestFirst ? left < right : left > right
        }
        return lhs.key < rhs.key
    }
}

/// What the user chose to see.
public nonisolated struct FleetFilter: Sendable, Equatable {
    /// The part of the fleet that the sidebar selects.
    public enum Scope: Sendable, Hashable {
        /// Each agent.
        case all
        /// Only the section "Needs Attention".
        case needsAttention
        /// The agents of one device, by its link.
        case device(DaemonID)
        /// The agents of one repo, by its name. The empty name means "no repo".
        case repo(String)
        /// The agents of one branch of one repo.
        case branch(repo: String, branch: String)
    }

    /// The scope of the sidebar.
    public var scope: Scope
    /// The state of the count strip, or `nil` for each state.
    public var state: AgentState?
    /// The harness, or `nil` for each harness.
    public var harness: String?
    /// The text of the filter field. Each word must occur in a field of the agent.
    public var text: String

    /// Creates a filter. The default shows each agent.
    public init(scope: Scope = .all, state: AgentState? = nil, harness: String? = nil, text: String = "") {
        self.scope = scope
        self.state = state
        self.harness = harness
        self.text = text
    }

    /// `true` when a state, a harness or a text limits the fleet. The scope does not count.
    public var isNarrowed: Bool {
        state != nil || harness != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `true` when the agent passes each part of the filter. The section of the agent is an input, because
    /// the scope `needsAttention` reads it.
    public func matches(_ agent: AgentSummary, section: FleetSection) -> Bool {
        switch scope {
        case .all: break
        case .needsAttention: if section != .needsAttention { return false }
        case .device(let id): if agent.deviceID != id { return false }
        case .repo(let name): if (agent.repo ?? "") != name { return false }
        case .branch(let repo, let branch):
            if (agent.repo ?? "") != repo || (agent.branch ?? "") != branch { return false }
        }
        if let state, agent.state != state {
            // The unknown counter includes states from newer daemons.
            guard state == .unknown, case .unrecognized = agent.state else { return false }
        }
        if let harness, agent.harness != harness { return false }
        return FleetFilter.matchesText(text, agent)
    }

    /// The largest count of words of the text filter that the app reads.
    /// Reason: a pasted text must not make each key press slow.
    static let maxWords = 8

    /// `true` when each word of `text` occurs in the title, the device, the repo, the branch, the activity,
    /// the harness, the model or the state word of the agent. Case and accents do not count.
    public static func matchesText(_ text: String, _ agent: AgentSummary) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).prefix(maxWords)
        guard !words.isEmpty else { return true }
        let fields = [
            agent.title, agent.device, agent.repo ?? "", agent.branch ?? "", agent.activity ?? "", agent.harness,
            agent.model ?? "", StateStyle(agent.state).label, agent.step ?? "", agent.folder ?? "",
        ]
        let haystack = fold(fields.joined(separator: "\n"))
        return words.allSatisfy { haystack.contains(fold(String($0))) }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

/// The counts of the fleet by state. They cover the whole fleet, with no filter, so the count strip never lies.
///
/// An agent of a device whose link is not live is not in `working`: the app cannot know that it still works.
/// `stale` counts it. Each other state counts each agent, because a request or a failure stays until the user acts.
public nonisolated struct FleetCounts: Sendable, Equatable {
    /// Agents in `needs_input`.
    public var needsYou = 0
    /// Agents in `failed`.
    public var failed = 0
    /// Agents in `suspect`.
    public var suspect = 0
    /// Agents in `working` on a device with a live link.
    public var working = 0
    /// Agents in `working` on a device whose link is not live. They are not in `working`.
    public var staleWorking = 0
    /// Agents of a device whose link is not live, in each state.
    public var stale = 0
    /// Agents in `ready`.
    public var ready = 0
    /// Agents in `idle`.
    public var idle = 0
    /// Agents in `ended`.
    public var ended = 0
    /// Agents in `unknown`, and agents with a state that this build does not know.
    public var unknown = 0
    /// Each agent.
    public var total = 0
    /// Agents in the section "Needs Attention".
    public var attention = 0

    /// Creates empty counts.
    public init() {}

    /// The count of one state. A state that this build does not know counts as `unknown`.
    public func count(of state: AgentState) -> Int {
        switch state {
        case .needsInput: return needsYou
        case .failed: return failed
        case .suspect: return suspect
        case .working: return working
        case .ready: return ready
        case .idle: return idle
        case .ended: return ended
        case .unknown, .unrecognized: return unknown
        }
    }

    mutating func add(_ state: AgentState, isStale: Bool = false) {
        total += 1
        if isStale { stale += 1 }
        switch state {
        case .needsInput: needsYou += 1
        case .failed: failed += 1
        case .suspect: suspect += 1
        case .working:
            if isStale { staleWorking += 1 } else { working += 1 }
        case .ready: ready += 1
        case .idle: idle += 1
        case .ended: ended += 1
        case .unknown, .unrecognized: unknown += 1
        }
    }
}

/// One group of agents in the sidebar: a device, a repo or a branch.
public nonisolated struct FleetGroup: Sendable, Equatable, Identifiable {
    /// The scope that selects the group.
    public var scope: FleetFilter.Scope
    /// The text of the row.
    public var label: String
    /// The count of agents.
    public var count: Int
    /// The state with the highest rank among the agents of the group.
    public var rollup: AgentState

    public var id: FleetFilter.Scope { scope }
}

/// The agents of one harness, for the sidebar.
public nonisolated struct HarnessGroup: Sendable, Equatable, Identifiable {
    /// The wire name of the harness, for example `claude-code`.
    public var harness: String
    /// The count of agents.
    public var count: Int
    /// The state with the highest rank among the agents of the harness.
    public var rollup: AgentState

    public var id: String { harness }
}

/// The fleet as the content area shows it: the agents of each section in display order, and the derived numbers.
public nonisolated struct FleetLayout: Sendable, Equatable {
    /// The agents of "Needs Attention", in display order.
    public var needsAttention: [AgentKey] = []
    /// The agents of "Active", in display order.
    public var active: [AgentKey] = []
    /// The agents of "Idle Today", in display order.
    public var idleToday: [AgentKey] = []
    /// The agents of "Dormant", in display order.
    public var dormant: [AgentKey] = []
    /// The counts of the whole fleet.
    public var counts = FleetCounts()
    /// One group for each device that has an agent, in the order of the names, then the link names.
    public var devices: [FleetGroup] = []
    /// One group for each repo, in the order of the names. "(no repo)" is last.
    public var repos: [FleetGroup] = []
    /// One group for each branch of each repo, in the order of the branch names, then the repo names.
    /// The label is the branch name. The repo name follows it when 2 repos have a branch of this name.
    public var branches: [FleetGroup] = []
    /// Each harness of the fleet, in the order of the names.
    public var harnesses: [String] = []
    /// One group for each harness, the largest first, then in the order of the names.
    public var harnessGroups: [HarnessGroup] = []
    /// The start time of the oldest state in "Dormant", or `nil`.
    public var dormantOldestSinceMs: Int64?
    /// The sum of the context tokens that the agents of "Dormant" hold, when the layout was made.
    /// The store builds the layout only when the order changes, so the view reads `FleetStore.dormantContextTokens`.
    public var dormantContextTokens: Int64 = 0

    /// Creates an empty layout.
    public init() {}

    /// The agents of one section.
    public subscript(section: FleetSection) -> [AgentKey] {
        switch section {
        case .needsAttention: return needsAttention
        case .active: return active
        case .idleToday: return idleToday
        case .dormant: return dormant
        }
    }

    /// Each agent that passes the filter, in display order: section by section.
    public var ordered: [AgentKey] { needsAttention + active + idleToday + dormant }

    /// The count of agents that pass the filter.
    public var visibleCount: Int { needsAttention.count + active.count + idleToday.count + dormant.count }

    /// Builds the layout.
    ///
    /// The counts and the groups cover each agent. The sections hold only the agents that pass the filter.
    ///
    /// - Parameters:
    ///   - agents: each agent of the fleet, in any order.
    ///   - filter: what the user chose to see.
    ///   - nowMs: the wall clock in ms since the Unix epoch. Only an idle agent with no substate reads it.
    public static func make(_ agents: [AgentSummary], filter: FleetFilter = FleetFilter(), nowMs: Int64) -> FleetLayout {
        var layout = FleetLayout()
        var sections: [FleetSection: [AgentSummary]] = [:]
        var devices: [DaemonID: (label: String, count: Int, rollup: AgentState)] = [:]
        var repos: [String: (count: Int, rollup: AgentState)] = [:]
        var branches: [String: (repo: String, branch: String, count: Int, rollup: AgentState)] = [:]
        var harnesses: [String: (count: Int, rollup: AgentState)] = [:]

        func higher(_ a: AgentState, _ b: AgentState) -> AgentState { a.rank <= b.rank ? a : b }

        for agent in agents {
            let section = FleetSection.of(
                state: agent.state, substate: agent.substate, confidence: agent.confidence, sinceMs: agent.sinceMs,
                nowMs: nowMs)
            layout.counts.add(agent.state, isStale: agent.isStale)
            if section == .needsAttention { layout.counts.attention += 1 }
            if !agent.harness.isEmpty {
                let harness = harnesses[agent.harness]
                harnesses[agent.harness] = ((harness?.count ?? 0) + 1, higher(harness?.rollup ?? agent.state, agent.state))
            }

            let device = devices[agent.deviceID]
            devices[agent.deviceID] = (
                agent.device, (device?.count ?? 0) + 1, higher(device?.rollup ?? agent.state, agent.state)
            )
            let repoName = agent.repo ?? ""
            let repo = repos[repoName]
            repos[repoName] = ((repo?.count ?? 0) + 1, higher(repo?.rollup ?? agent.state, agent.state))
            if let branchName = agent.branch, agent.repo != nil {
                // U+0000 cannot occur in a repo name or a branch name, so the pair key is unique.
                let pair = repoName + "\u{0}" + branchName
                let branch = branches[pair]
                branches[pair] = (
                    repoName, branchName, (branch?.count ?? 0) + 1, higher(branch?.rollup ?? agent.state, agent.state)
                )
            }

            if filter.matches(agent, section: section) {
                sections[section, default: []].append(agent)
            }
        }

        for section in FleetSection.allCases {
            let sorted = (sections[section] ?? []).sorted { FleetSort.precedes($0, $1, in: section) }
            let keys = sorted.map(\.key)
            switch section {
            case .needsAttention: layout.needsAttention = keys
            case .active: layout.active = keys
            case .idleToday: layout.idleToday = keys
            case .dormant:
                layout.dormant = keys
                layout.dormantOldestSinceMs = sorted.compactMap(\.sinceMs).min()
                layout.dormantContextTokens = sorted.reduce(0) { $0 &+ max(0, $1.contextTokens) }
            }
        }

        layout.devices = devices
            .sorted { ($0.value.label, $0.key.rawValue) < ($1.value.label, $1.key.rawValue) }
            .map { FleetGroup(scope: .device($0.key), label: $0.value.label, count: $0.value.count, rollup: $0.value.rollup) }
        // "(no repo)" has the empty name. It goes last.
        layout.repos = repos.keys.sorted { ($0.isEmpty ? 1 : 0, $0) < ($1.isEmpty ? 1 : 0, $1) }.compactMap { name in
            repos[name].map {
                FleetGroup(scope: .repo(name), label: name.isEmpty ? Format.noRepo : name, count: $0.count, rollup: $0.rollup)
            }
        }
        // A branch name that occurs in one repo only is its own label. The repo follows when the name is not unique.
        var reposOfBranch: [String: Int] = [:]
        for branch in branches.values { reposOfBranch[branch.branch, default: 0] += 1 }
        layout.branches = branches.values
            .sorted { ($0.branch, $0.repo) < ($1.branch, $1.repo) }
            .map { branch in
                let unique = (reposOfBranch[branch.branch] ?? 0) <= 1
                return FleetGroup(
                    scope: .branch(repo: branch.repo, branch: branch.branch),
                    label: unique ? branch.branch : "\(branch.branch) (\(branch.repo))", count: branch.count,
                    rollup: branch.rollup)
            }
        layout.harnesses = harnesses.keys.sorted()
        layout.harnessGroups = harnesses
            .map { HarnessGroup(harness: $0.key, count: $0.value.count, rollup: $0.value.rollup) }
            .sorted { ($1.count, $0.harness) < ($0.count, $1.harness) }
        return layout
    }
}

/// A direction of the arrow keys.
public nonisolated enum MoveDirection: Sendable, CaseIterable {
    /// The agent before, in the display order.
    case left
    /// The agent after, in the display order.
    case right
    /// The agent one row above.
    case up
    /// The agent one row below.
    case down
}

/// The rule of the arrow keys in the fleet, as a pure function.
public nonisolated enum FleetNavigation {
    /// One block of the display: the agents of a section, in rows of `columns` agents.
    public struct Block: Sendable, Equatable {
        /// The agents, in display order.
        public var keys: [AgentKey]
        /// The count of agents in one row. At least 1.
        public var columns: Int

        /// Creates a block.
        public init(keys: [AgentKey], columns: Int) {
            self.keys = keys
            self.columns = max(1, columns)
        }
    }

    /// The agent that has the selection after one key press.
    ///
    /// - With no selection, or a selection that the blocks do not hold, `right` and `down` give the first agent,
    ///   and `left` and `up` give the last one.
    /// - `left` and `right` move by one agent and cross the block borders.
    /// - `up` and `down` move by one row and keep the column. A row that is shorter gives its last agent.
    /// - At each end the selection stays.
    public static func move(from selection: AgentKey?, _ direction: MoveDirection, in blocks: [Block]) -> AgentKey? {
        let blocks = blocks.filter { !$0.keys.isEmpty }
        guard let first = blocks.first?.keys.first, let last = blocks.last?.keys.last else { return nil }
        var found: (block: Int, index: Int)?
        if let selection {
            for (number, block) in blocks.enumerated() {
                if let index = block.keys.firstIndex(of: selection) {
                    found = (number, index)
                    break
                }
            }
        }
        guard let found else { return direction == .right || direction == .down ? first : last }
        let block = blocks[found.block]
        let index = found.index
        let count = block.keys.count
        let column = index % block.columns
        switch direction {
        case .left:
            if index > 0 { return block.keys[index - 1] }
            return found.block > 0 ? blocks[found.block - 1].keys.last : block.keys[index]
        case .right:
            if index < count - 1 { return block.keys[index + 1] }
            return found.block < blocks.count - 1 ? blocks[found.block + 1].keys.first : block.keys[index]
        case .down:
            if index + block.columns < count { return block.keys[index + block.columns] }
            // A last row that is shorter: go to its last agent.
            if index / block.columns < (count - 1) / block.columns { return block.keys[count - 1] }
            guard found.block < blocks.count - 1 else { return block.keys[index] }
            let next = blocks[found.block + 1]
            return next.keys[min(column, next.columns - 1, next.keys.count - 1)]
        case .up:
            if index - block.columns >= 0 { return block.keys[index - block.columns] }
            guard found.block > 0 else { return block.keys[index] }
            let previous = blocks[found.block - 1]
            let lastRowStart = ((previous.keys.count - 1) / previous.columns) * previous.columns
            return previous.keys[min(lastRowStart + min(column, previous.columns - 1), previous.keys.count - 1)]
        }
    }
}

// The derived values of the fleet as table tests: sections, the rank sort, counts, groups, filters, the arrow keys.
import Foundation
import OrchCore
import Testing

@testable import OrchUI

private let now: Int64 = FleetFixtures.nowMs
private let hour: Int64 = 3_600_000

private func key(_ id: String, machine: String = "m1") -> AgentKey { AgentKey(machine: machine, id: id) }

/// A summary with an age in minutes, so each table row stays short.
private func agent(
    _ id: String, _ state: AgentState, substate: AgentSubstate? = nil, confidence: Confidence = .high, ageMinutes: Int64? = 1,
    harness: String = "claude-code", device: String = "laptop", repo: String? = "shop-api", branch: String? = "main",
    title: String? = nil, activity: String? = nil, model: String? = nil, context: Int64 = 0, machine: String = "m1"
) -> AgentSummary {
    AgentSummary(
        key: key(id, machine: machine), title: title ?? id, state: state, substate: substate, confidence: confidence,
        sinceMs: ageMinutes.map { now - $0 * 60_000 }, harness: harness, model: model, activity: activity, device: device,
        repo: repo, branch: branch, contextTokens: context)
}

@Suite("FleetLayout")
struct FleetLayoutTests {
    // MARK: Sections

    struct SectionCase: Sendable, CustomTestStringConvertible {
        var state: AgentState
        var substate: AgentSubstate?
        var confidence: Confidence = .high
        var ageHours: Int64? = 1
        var expected: FleetSection
        var testDescription: String {
            "\(state.wireValue)/\(substate?.wireValue ?? "-")/\(confidence.wireValue)/\(ageHours.map { "\($0)h" } ?? "no age")"
        }
    }

    static let sectionCases: [SectionCase] = [
        SectionCase(state: .needsInput, substate: .permission, expected: .needsAttention),
        SectionCase(state: .needsInput, confidence: .low, expected: .needsAttention),
        SectionCase(state: .failed, substate: .crashed, expected: .needsAttention),
        SectionCase(state: .suspect, substate: .loop, confidence: .high, expected: .needsAttention),
        SectionCase(state: .suspect, substate: .stall, confidence: .medium, expected: .needsAttention),
        // A suspect with low confidence never enters the queue.
        SectionCase(state: .suspect, substate: .burn, confidence: .low, expected: .active),
        SectionCase(state: .working, substate: .thinking, expected: .active),
        SectionCase(state: .working, ageHours: 72, expected: .active),
        SectionCase(state: .ready, substate: .turnEnded, expected: .active),
        SectionCase(state: .idle, substate: .recent, ageHours: 1, expected: .idleToday),
        // The substate of the daemon wins over the age that the app computes.
        SectionCase(state: .idle, substate: .recent, ageHours: 100, expected: .idleToday),
        SectionCase(state: .idle, substate: .dormant, ageHours: 1, expected: .dormant),
        SectionCase(state: .idle, ageHours: 23, expected: .idleToday),
        SectionCase(state: .idle, ageHours: 24, expected: .dormant),
        SectionCase(state: .idle, ageHours: nil, expected: .idleToday),
        SectionCase(state: .idle, substate: .unrecognized("napping"), ageHours: 30, expected: .dormant),
        SectionCase(state: .unknown, expected: .dormant),
        SectionCase(state: .ended, expected: .dormant),
        SectionCase(state: .unrecognized("paused"), expected: .dormant),
    ]

    @Test("each state has one section", arguments: sectionCases)
    func section(_ test: SectionCase) {
        let section = FleetSection.of(
            state: test.state, substate: test.substate, confidence: test.confidence,
            sinceMs: test.ageHours.map { now - $0 * hour }, nowMs: now)
        #expect(section == test.expected)
    }

    @Test("the sections have a display order and a title")
    func sectionOrder() {
        #expect(FleetSection.allCases == [.needsAttention, .active, .idleToday, .dormant])
        #expect(FleetSection.allCases.map(\.title) == ["Needs Attention", "Active", "Idle Today", "Dormant"])
        #expect(FleetSection.needsAttention < FleetSection.active)
    }

    // MARK: Rank sort

    struct SortCase: Sendable, CustomTestStringConvertible {
        var name: String
        var agents: [AgentSummary]
        var needsAttention: [String] = []
        var active: [String] = []
        var idleToday: [String] = []
        var dormant: [String] = []
        var testDescription: String { name }
    }

    static let sortCases: [SortCase] = [
        SortCase(
            name: "attention: a request, then a failure, then a suspect",
            agents: [
                agent("suspect", .suspect, confidence: .medium, ageMinutes: 90), agent("failed", .failed, ageMinutes: 5),
                agent("needs", .needsInput, ageMinutes: 1),
            ],
            needsAttention: ["needs", "failed", "suspect"]),
        SortCase(
            name: "attention: in one tier the longest wait is first",
            agents: [
                agent("new", .needsInput, ageMinutes: 1), agent("old", .needsInput, ageMinutes: 40),
                agent("mid", .needsInput, ageMinutes: 10),
            ],
            needsAttention: ["old", "mid", "new"]),
        SortCase(
            name: "attention: a high-confidence suspect is in tier 2, after each failure",
            agents: [
                agent("suspect-high", .suspect, confidence: .high, ageMinutes: 300), agent("failed", .failed, ageMinutes: 1),
                agent("suspect-medium", .suspect, confidence: .medium, ageMinutes: 400),
            ],
            needsAttention: ["failed", "suspect-high", "suspect-medium"]),
        SortCase(
            name: "active: working before ready, and a low-confidence suspect before both",
            agents: [
                agent("ready", .ready, ageMinutes: 50), agent("working", .working, ageMinutes: 2),
                agent("maybe", .suspect, confidence: .low, ageMinutes: 1),
            ],
            active: ["maybe", "working", "ready"]),
        SortCase(
            name: "active: in one state the oldest state is first, so a new agent goes to the end",
            agents: [
                agent("w-new", .working, ageMinutes: 1), agent("w-old", .working, ageMinutes: 30),
                agent("w-mid", .working, ageMinutes: 7),
            ],
            active: ["w-old", "w-mid", "w-new"]),
        SortCase(
            name: "idle today: the newest state is first",
            agents: [
                agent("i-old", .idle, substate: .recent, ageMinutes: 600), agent("i-new", .idle, substate: .recent, ageMinutes: 20),
            ],
            idleToday: ["i-new", "i-old"]),
        SortCase(
            name: "dormant: unknown, then idle, then ended; the newest first in each",
            agents: [
                agent("ended", .ended, ageMinutes: 10), agent("idle-old", .idle, substate: .dormant, ageMinutes: 9_000),
                agent("unknown", .unknown, ageMinutes: 99_999), agent("idle-new", .idle, substate: .dormant, ageMinutes: 2_000),
                agent("future", .unrecognized("paused"), ageMinutes: 5),
            ],
            dormant: ["future", "unknown", "idle-new", "idle-old", "ended"]),
        SortCase(
            name: "an agent with no start time is last in its group",
            agents: [
                agent("no-time", .working, ageMinutes: nil), agent("timed", .working, ageMinutes: 3),
                agent("ready", .ready, ageMinutes: 500),
            ],
            active: ["timed", "no-time", "ready"]),
        SortCase(
            name: "equal agents sort by key, so the order is stable",
            agents: [agent("b", .working), agent("c", .working), agent("a", .working), agent("a", .working, machine: "m0")],
            active: ["a", "a", "b", "c"]),
    ]

    @Test("the rank sort", arguments: sortCases)
    func sort(_ test: SortCase) {
        // The order of the input must not change the result.
        for agents in [test.agents, test.agents.reversed()] {
            let layout = FleetLayout.make(agents, nowMs: now)
            #expect(layout.needsAttention.map(\.id) == test.needsAttention)
            #expect(layout.active.map(\.id) == test.active)
            #expect(layout.idleToday.map(\.id) == test.idleToday)
            #expect(layout.dormant.map(\.id) == test.dormant)
        }
    }

    @Test("the sort is a strict order on a mixed fleet")
    func sortIsStrict() {
        let agents = FleetFixtures.agents.enumerated().map { index, fixture in
            agent(
                fixture.id, fixture.record.state, substate: fixture.record.substate, confidence: fixture.record.confidence,
                ageMinutes: Int64(index % 4))
        }
        for section in FleetSection.allCases {
            for left in agents {
                #expect(!FleetSort.precedes(left, left, in: section))
                for right in agents where left.key != right.key {
                    // Exactly one of 2 different agents is before the other.
                    #expect(FleetSort.precedes(left, right, in: section) != FleetSort.precedes(right, left, in: section))
                }
            }
        }
    }

    @Test("the tiers of the attention queue")
    func tiers() {
        #expect(FleetSort.tier(state: .needsInput, confidence: .low) == 1)
        #expect(FleetSort.tier(state: .failed, confidence: .medium) == 2)
        #expect(FleetSort.tier(state: .suspect, confidence: .high) == 2)
        #expect(FleetSort.tier(state: .suspect, confidence: .medium) == 3)
        #expect(FleetSort.tier(state: .working, confidence: .high) == 3)
    }

    // MARK: Counts

    static let fleet: [AgentSummary] = [
        agent("n1", .needsInput, harness: "claude-code", device: "laptop", repo: "shop-api", branch: "lane/auth", title: "auth-fixes"),
        agent("n2", .needsInput, harness: "codex", device: "worker", repo: "web-app", branch: "main", title: "Checkout Flow"),
        agent("f1", .failed, device: "worker", repo: "shop-api", branch: "main", activity: "API error 529"),
        agent("s1", .suspect, confidence: .medium, device: "laptop", repo: "web-app", branch: "perf/load"),
        agent("s2", .suspect, confidence: .low, device: "laptop", repo: "web-app", branch: "perf/load"),
        agent("w1", .working, device: "laptop", repo: "shop-api", branch: "lane/auth", model: "claude-sonnet-5-5"),
        agent("w2", .working, harness: "codex", device: "worker", repo: "infra-tools", branch: "main"),
        agent("r1", .ready, device: "laptop", repo: nil, branch: nil, title: "scratch"),
        agent("i1", .idle, substate: .recent, device: "laptop", repo: "shop-api", branch: "main", context: 100),
        agent("d1", .idle, substate: .dormant, ageMinutes: 5_000, device: "worker", repo: "web-app", branch: "main", context: 31_000),
        agent("e1", .ended, ageMinutes: 9_000, device: "laptop", repo: nil, branch: nil, context: 12_000),
        agent("u1", .unknown, ageMinutes: 30, device: "worker", repo: "infra-tools", branch: "main", context: -5),
        agent("x1", .unrecognized("paused"), harness: "", device: "worker", repo: "infra-tools", branch: "main"),
    ]

    @Test("the counts cover each agent by state")
    func counts() {
        let counts = FleetLayout.make(Self.fleet, nowMs: now).counts
        #expect(counts.needsYou == 2)
        #expect(counts.failed == 1)
        #expect(counts.suspect == 2)
        #expect(counts.working == 2)
        #expect(counts.ready == 1)
        #expect(counts.idle == 2)
        #expect(counts.ended == 1)
        // A state that this build does not know counts as unknown.
        #expect(counts.unknown == 2)
        #expect(counts.total == Self.fleet.count)
        // The low-confidence suspect is not in the queue.
        #expect(counts.attention == 4)
        #expect(counts.count(of: .needsInput) == 2)
        #expect(counts.count(of: .working) == 2)
        #expect(counts.count(of: .unrecognized("other")) == 2)
        #expect(FleetLayout.make([], nowMs: now).counts == FleetCounts())
    }

    @Test("a filter does not change the counts or the groups")
    func countsIgnoreTheFilter() {
        let all = FleetLayout.make(Self.fleet, nowMs: now)
        let narrow = FleetLayout.make(
            Self.fleet, filter: FleetFilter(scope: .device(DaemonID("worker")), state: .working, text: "infra"), nowMs: now)
        #expect(narrow.counts == all.counts)
        #expect(narrow.devices == all.devices)
        #expect(narrow.repos == all.repos)
        #expect(narrow.branches == all.branches)
        #expect(narrow.harnesses == all.harnesses)
        #expect(narrow.visibleCount == 1)
        #expect(all.visibleCount == Self.fleet.count)
        #expect(all.ordered.count == Self.fleet.count)
        #expect(Set(all.ordered).count == Self.fleet.count)
    }

    @Test("the dormant summary has the oldest state and the context tokens")
    func dormantSummary() {
        let layout = FleetLayout.make(Self.fleet, nowMs: now)
        #expect(layout[.dormant].map(\.id) == ["x1", "u1", "d1", "e1"])
        #expect(layout.dormantOldestSinceMs == now - 9_000 * 60_000)
        // A negative count of a faulty daemon adds nothing.
        #expect(layout.dormantContextTokens == 43_000)
        let none = FleetLayout.make([agent("w", .working)], nowMs: now)
        #expect(none.dormantOldestSinceMs == nil)
        #expect(none.dormantContextTokens == 0)
    }

    // MARK: Groups

    @Test("the device groups have a count and the state of the highest rank")
    func deviceGroups() {
        let layout = FleetLayout.make(Self.fleet, nowMs: now)
        #expect(layout.devices.map(\.label) == ["laptop", "worker"])
        #expect(layout.devices.map(\.count) == [7, 6])
        #expect(layout.devices.map(\.rollup) == [.needsInput, .needsInput])
        #expect(layout.devices.map(\.scope) == [.device(DaemonID("laptop")), .device(DaemonID("worker"))])
    }

    @Test("the repo groups put the agents with no repo last")
    func repoGroups() {
        let layout = FleetLayout.make(Self.fleet, nowMs: now)
        #expect(layout.repos.map(\.label) == ["infra-tools", "shop-api", "web-app", Format.noRepo])
        #expect(layout.repos.map(\.count) == [3, 4, 4, 2])
        #expect(layout.repos.map(\.rollup) == [.working, .needsInput, .needsInput, .ready])
        #expect(layout.repos.last?.scope == .repo(""))
    }

    @Test("a branch group has the branch name, and the repo name when 2 repos have this branch")
    func branchGroups() {
        let layout = FleetLayout.make(Self.fleet, nowMs: now)
        #expect(
            layout.branches.map(\.label) == [
                "lane/auth", "main (infra-tools)", "main (shop-api)", "main (web-app)", "perf/load",
            ])
        #expect(layout.branches.map(\.count) == [2, 3, 2, 2, 2])
        #expect(layout.branches.map(\.rollup) == [.needsInput, .working, .failed, .needsInput, .suspect])
        #expect(layout.branches.first?.scope == .branch(repo: "shop-api", branch: "lane/auth"))
        // An agent with no repo has no branch group.
        #expect(layout.branches.reduce(0) { $0 + $1.count } == Self.fleet.count - 2)
    }

    @Test("the harness list has each harness once")
    func harnesses() {
        #expect(FleetLayout.make(Self.fleet, nowMs: now).harnesses == ["claude-code", "codex"])
    }

    // MARK: Filters

    struct FilterCase: Sendable, CustomTestStringConvertible {
        var name: String
        var filter: FleetFilter
        var expected: [String]
        var testDescription: String { name }
    }

    static let filterCases: [FilterCase] = [
        FilterCase(
            name: "no filter", filter: FleetFilter(),
            expected: ["n1", "n2", "f1", "s1", "s2", "w1", "w2", "r1", "i1", "x1", "u1", "d1", "e1"]),
        FilterCase(name: "scope: needs attention", filter: FleetFilter(scope: .needsAttention), expected: ["n1", "n2", "f1", "s1"]),
        FilterCase(
            name: "scope: device", filter: FleetFilter(scope: .device(DaemonID("worker"))), expected: ["n2", "f1", "w2", "x1", "u1", "d1"]),
        FilterCase(name: "scope: repo", filter: FleetFilter(scope: .repo("shop-api")), expected: ["n1", "f1", "w1", "i1"]),
        FilterCase(name: "scope: no repo", filter: FleetFilter(scope: .repo("")), expected: ["r1", "e1"]),
        FilterCase(
            name: "scope: branch of one repo", filter: FleetFilter(scope: .branch(repo: "web-app", branch: "main")),
            expected: ["n2", "d1"]),
        FilterCase(name: "scope: a device with no agent", filter: FleetFilter(scope: .device(DaemonID("phone"))), expected: []),
        FilterCase(name: "state: working", filter: FleetFilter(state: .working), expected: ["w1", "w2"]),
        FilterCase(name: "state: suspect, each confidence", filter: FleetFilter(state: .suspect), expected: ["s1", "s2"]),
        FilterCase(name: "state and scope", filter: FleetFilter(scope: .device(DaemonID("laptop")), state: .needsInput), expected: ["n1"]),
        FilterCase(name: "harness", filter: FleetFilter(harness: "codex"), expected: ["n2", "w2"]),
        FilterCase(name: "text: title", filter: FleetFilter(text: "auth-fixes"), expected: ["n1"]),
        FilterCase(name: "text: case does not count", filter: FleetFilter(text: "CHECKOUT"), expected: ["n2"]),
        FilterCase(name: "text: accents do not count", filter: FleetFilter(text: "chéckout"), expected: ["n2"]),
        FilterCase(name: "text: activity", filter: FleetFilter(text: "529"), expected: ["f1"]),
        FilterCase(name: "text: model", filter: FleetFilter(text: "sonnet"), expected: ["w1"]),
        FilterCase(name: "text: device", filter: FleetFilter(text: "worker"), expected: ["n2", "f1", "w2", "x1", "u1", "d1"]),
        FilterCase(name: "text: branch", filter: FleetFilter(text: "perf/"), expected: ["s1", "s2"]),
        FilterCase(name: "text: state word", filter: FleetFilter(text: "failed"), expected: ["f1"]),
        FilterCase(name: "text: each word must occur", filter: FleetFilter(text: "worker   infra"), expected: ["w2", "x1", "u1"]),
        FilterCase(name: "text: a word that no agent has", filter: FleetFilter(text: "worker zebra"), expected: []),
        FilterCase(
            name: "text: only spaces", filter: FleetFilter(text: "  \n "),
            expected: ["n1", "n2", "f1", "s1", "s2", "w1", "w2", "r1", "i1", "x1", "u1", "d1", "e1"]),
        FilterCase(
            name: "each part at the same time",
            filter: FleetFilter(scope: .repo("infra-tools"), state: .working, harness: "codex", text: "main"), expected: ["w2"]),
    ]

    @Test("a filter keeps the agents that pass each part", arguments: filterCases)
    func filter(_ test: FilterCase) {
        let layout = FleetLayout.make(Self.fleet, filter: test.filter, nowMs: now)
        #expect(layout.ordered.map(\.id) == test.expected)
    }

    @Test("a filter is narrowed by a state, a harness or a text, not by the scope")
    func narrowed() {
        #expect(!FleetFilter().isNarrowed)
        #expect(!FleetFilter(scope: .device(DaemonID("laptop"))).isNarrowed)
        #expect(!FleetFilter(text: "   ").isNarrowed)
        #expect(FleetFilter(state: .failed).isNarrowed)
        #expect(FleetFilter(harness: "codex").isNarrowed)
        #expect(FleetFilter(text: "a").isNarrowed)
    }

    @Test("the text filter reads a bounded count of words")
    func textWordLimit() {
        let subject = agent("n1", .needsInput, title: "auth-fixes")
        let words = Array(repeating: "auth", count: FleetFilter.maxWords).joined(separator: " ")
        #expect(FleetFilter.matchesText(words, subject))
        // The word after the limit is not read, so it cannot reject the agent.
        #expect(FleetFilter.matchesText(words + " zebra", subject))
        #expect(!FleetFilter.matchesText("zebra " + words, subject))
    }

    // MARK: Store and filter

    @MainActor
    @Test("the store applies the count strip filter, the scope and the text")
    func storeFilters() throws {
        let store = try FleetFixtures.store(for: .twentyAgents)
        let total = store.layout.counts.total
        #expect(total == 20)
        #expect(store.layout.visibleCount == 20)

        store.toggleStateFilter(.failed)
        #expect(store.filter.state == .failed)
        #expect(store.layout.visibleCount == store.layout.counts.failed)
        // A second click on the same counter removes the filter.
        store.toggleStateFilter(.failed)
        #expect(store.filter.state == nil)
        store.toggleStateFilter(.failed)
        store.toggleStateFilter(.working)
        #expect(store.filter.state == .working)
        #expect(store.layout.visibleCount == store.layout.counts.working)

        store.scope = .device(DaemonID("worker"))
        #expect(store.layout.ordered.allSatisfy { store.agent($0)?.daemon.name == "worker" })
        store.filterText = "no agent has this text"
        #expect(store.layout.visibleCount == 0)
        #expect(store.layout.counts.total == total)

        store.clearNarrowing()
        #expect(store.filter == FleetFilter(scope: .device(DaemonID("worker"))))
        #expect(store.layout.visibleCount == store.layout.devices.first { $0.label == "worker" }?.count)
    }

    @MainActor
    @Test("an agent that leaves the filter loses the selection")
    func selectionFollowsTheFilter() throws {
        let store = try FleetFixtures.store(for: .threeAgents)
        let selected = try #require(store.layout.active.first)
        store.selection = selected
        store.filterText = "no agent has this text"
        #expect(store.selection == nil)
    }

    // MARK: Arrow keys

    struct MoveCase: Sendable, CustomTestStringConvertible {
        var from: String?
        var direction: MoveDirection
        var expected: String?
        var testDescription: String { "\(from ?? "nothing") \(direction)" }
    }

    /// Block 1 has 2 rows of 3 and one row of 1: a b c / d e f / g. Block 2 has one row of 2: h i. Block 3 is a list: j / k.
    static let blocks = [
        FleetNavigation.Block(keys: ["a", "b", "c", "d", "e", "f", "g"].map { key($0) }, columns: 3),
        FleetNavigation.Block(keys: [], columns: 3),
        FleetNavigation.Block(keys: ["h", "i"].map { key($0) }, columns: 3),
        FleetNavigation.Block(keys: ["j", "k"].map { key($0) }, columns: 1),
    ]

    static let moveCases: [MoveCase] = [
        MoveCase(from: nil, direction: .right, expected: "a"), MoveCase(from: nil, direction: .down, expected: "a"),
        MoveCase(from: nil, direction: .left, expected: "k"), MoveCase(from: nil, direction: .up, expected: "k"),
        MoveCase(from: "gone", direction: .down, expected: "a"),
        MoveCase(from: "a", direction: .right, expected: "b"), MoveCase(from: "c", direction: .right, expected: "d"),
        MoveCase(from: "g", direction: .right, expected: "h"), MoveCase(from: "i", direction: .right, expected: "j"),
        MoveCase(from: "k", direction: .right, expected: "k"),
        MoveCase(from: "b", direction: .left, expected: "a"), MoveCase(from: "a", direction: .left, expected: "a"),
        MoveCase(from: "h", direction: .left, expected: "g"), MoveCase(from: "j", direction: .left, expected: "i"),
        MoveCase(from: "a", direction: .down, expected: "d"), MoveCase(from: "b", direction: .down, expected: "e"),
        MoveCase(from: "d", direction: .down, expected: "g"),
        // The last row is shorter: the selection goes to its last agent.
        MoveCase(from: "e", direction: .down, expected: "g"), MoveCase(from: "f", direction: .down, expected: "g"),
        MoveCase(from: "g", direction: .down, expected: "h"), MoveCase(from: "h", direction: .down, expected: "j"),
        MoveCase(from: "i", direction: .down, expected: "j"), MoveCase(from: "j", direction: .down, expected: "k"),
        MoveCase(from: "k", direction: .down, expected: "k"),
        MoveCase(from: "a", direction: .up, expected: "a"), MoveCase(from: "c", direction: .up, expected: "c"),
        MoveCase(from: "e", direction: .up, expected: "b"), MoveCase(from: "g", direction: .up, expected: "d"),
        MoveCase(from: "h", direction: .up, expected: "g"), MoveCase(from: "i", direction: .up, expected: "g"),
        MoveCase(from: "j", direction: .up, expected: "h"), MoveCase(from: "k", direction: .up, expected: "j"),
    ]

    @Test("the arrow keys move the selection", arguments: moveCases)
    func move(_ test: MoveCase) {
        let result = FleetNavigation.move(from: test.from.map { key($0) }, test.direction, in: Self.blocks)
        #expect(result?.id == test.expected)
    }

    @Test("the arrow keys give nothing in an empty fleet")
    func moveInEmptyFleet() {
        for direction in MoveDirection.allCases {
            #expect(FleetNavigation.move(from: nil, direction, in: []) == nil)
            #expect(FleetNavigation.move(from: key("a"), direction, in: [FleetNavigation.Block(keys: [], columns: 2)]) == nil)
        }
        // A column count below 1 is not valid. The block uses 1.
        #expect(FleetNavigation.Block(keys: [key("a")], columns: 0).columns == 1)
    }

    @Test("each agent is in reach of the arrow keys")
    func moveReachesEachAgent() {
        var seen: [String] = []
        var selection: AgentKey?
        for _ in 0..<20 {
            let next = FleetNavigation.move(from: selection, .right, in: Self.blocks)
            if next == selection { break }
            selection = next
            if let next { seen.append(next.id) }
        }
        #expect(seen == ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k"])
    }
}

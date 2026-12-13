// The palette index: order, ties and the 16 ms budget for 500 agents.
import Foundation
import Testing

@testable import OrchUI

@Suite("PaletteIndex")
struct PaletteIndexTests {
    @Test("an empty query gives no hit")
    func empty() {
        let index = PaletteIndex(agents: PaletteFixtures.small)
        #expect(index.search(FuzzyQuery("")).isEmpty)
        #expect(index.search(FuzzyQuery("a"), limit: 0).isEmpty)
    }

    @Test("equal scores keep the source order")
    func stableOrder() {
        let agents = (0..<5).map {
            PaletteAgent(id: "x\($0)", title: "same title", harness: "Codex", state: .working)
        }
        let hits = PaletteIndex(agents: agents).search(FuzzyQuery("same"), includeActions: false)
        #expect(hits.map(\.target) == (0..<5).map { .agent($0) })
    }

    @Test("an eligibility filter removes agents")
    func eligibility() {
        let index = PaletteIndex(agents: PaletteFixtures.small)
        let hits = index.search(FuzzyQuery("a"), includeActions: false) { $0.state == .failed }
        #expect(hits.map(\.target) == [.agent(2)])
    }

    /// The time of one search for each query of a typed word, over several rounds, sorted.
    private func measure(agents: Int) -> [Duration] {
        let index = PaletteIndex(agents: PaletteFixtures.agents(count: agents))
        // The prefixes of one typed word, single letters that match many agents, two words, and a miss.
        let queries = ["f", "fi", "fix", "fix f", "fix fl", "fix flaky", "a", "e", "in", "r", "cl", "claude cod", "main work", "zz"]
        let clock = ContinuousClock()
        var times: [Duration] = []
        for _ in 0..<20 {
            for text in queries {
                let query = FuzzyQuery(text)
                times.append(clock.measure { _ = index.search(query) })
            }
        }
        return times.sorted()
    }

    @Test("a search of 500 agents takes under 16 ms for each key of a typed query")
    func budget() {
        let times = measure(agents: 500)
        let median = times[times.count / 2]
        let worst = times[times.count - 1]
        print("palette search, 500 agents: median \(median), worst \(worst)")
        // The release target is 16 ms. A debug build runs this code about 40 times slower than a release
        // build (bounds checks, no inlining), so a debug run gets a wider bound. A release run uses the real one.
        #if DEBUG
            let bound = Duration.milliseconds(250)
        #else
            let bound = Duration.milliseconds(16)
        #endif
        #expect(worst < bound, "worst search: \(worst)")
    }
}
